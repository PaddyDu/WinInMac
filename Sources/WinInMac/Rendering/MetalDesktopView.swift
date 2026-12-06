import AppKit
import MetalKit
import RDPBridge

@MainActor
public protocol MetalDesktopViewDelegate: AnyObject {
    func desktopView(_ view: MetalDesktopView, handleKeyAction action: KeyAction)
    func desktopView(_ view: MetalDesktopView, sendScancodeEvents events: [RDPKeyEvent])
    func desktopView(_ view: MetalDesktopView, sendMouseFlags flags: UInt16, x: UInt16, y: UInt16)
    func desktopView(_ view: MetalDesktopView, sendExtendedMouseFlags flags: UInt16, x: UInt16, y: UInt16)
    func desktopView(_ view: MetalDesktopView, sendWheelFlags flags: UInt16, x: UInt16, y: UInt16)
    func desktopView(_ view: MetalDesktopView, didDropFiles urls: [URL], at remotePoint: (x: UInt16, y: UInt16)?)
}

private enum RDPPointerFlags {
    static let hwWheel: UInt16 = 0x0400
    static let wheel: UInt16 = 0x0200
    static let wheelNegative: UInt16 = 0x0100
    static let move: UInt16 = 0x0800
    static let down: UInt16 = 0x8000
    static let button1: UInt16 = 0x1000
    static let button2: UInt16 = 0x2000
    static let button3: UInt16 = 0x4000
    static let xButton1: UInt16 = 0x0001
    static let xButton2: UInt16 = 0x0002
}

private final class SessionHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var session: OpaquePointer?

    func set(_ session: OpaquePointer?) {
        lock.lock()
        self.session = session
        lock.unlock()
    }

    func get() -> OpaquePointer? {
        lock.lock()
        let s = session
        lock.unlock()
        return s
    }
}

private final class DesktopStagingBufferPool: @unchecked Sendable {
    private let lock = NSLock()
    private var idleBuffers: [MTLBuffer] = []

    func acquire(device: MTLDevice, minBytes: Int) -> MTLBuffer? {
        lock.lock()
        var chosenIndex: Int?
        for i in idleBuffers.indices where idleBuffers[i].length >= minBytes {
            chosenIndex = i
            break
        }
        let reused = chosenIndex.map { idleBuffers.remove(at: $0) }
        if reused == nil && idleBuffers.count >= 3 {
            idleBuffers.removeFirst()
        }
        lock.unlock()
        if let reused {
            return reused
        }
        return device.makeBuffer(length: minBytes, options: .storageModeShared)
    }

    func release(_ buffer: MTLBuffer) {
        lock.lock()
        if idleBuffers.count < 3 {
            idleBuffers.append(buffer)
        }
        lock.unlock()
    }
}

public final class MetalDesktopView: MTKView, MTKViewDelegate {
    public weak var inputDelegate: MetalDesktopViewDelegate?
    public var shortcutMappingEnabled: Bool = true
    public let shortcutTranslator = ShortcutTranslator()

    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var texture: MTLTexture?

    private nonisolated let sessionHolder = SessionHolder()
    private nonisolated let stagingPool = DesktopStagingBufferPool()

    private var currentRemoteSize: CGSize = .zero
    private var scrollAccumulatorY: CGFloat = 0
    private var scrollAccumulatorX: CGFloat = 0
    private var magnifyAccumulator: CGFloat = 0
    private var trackingArea: NSTrackingArea?
    private var remoteCursorState: RemoteCursorState = .defaultArrow
    private var isMouseInside: Bool = false
    private var hasUnpresentedFrame: Bool = false
    private var retryDrawWorkItem: DispatchWorkItem?
    nonisolated(unsafe) private var occlusionObserver: NSObjectProtocol?

    private struct QuadUniforms {
        var scale: SIMD2<Float>
        var offset: SIMD2<Float>
        var uvOrigin: SIMD2<Float>
        var uvSize: SIMD2<Float>
    }

    public init(frame frameRect: NSRect) {
        let device = MTLCreateSystemDefaultDevice()
        super.init(frame: frameRect, device: device)
        configureMetal(device: device)
    }

    required init(coder: NSCoder) {
        let device = MTLCreateSystemDefaultDevice()
        super.init(coder: coder)
        self.device = device
        configureMetal(device: device)
    }

    deinit {
        retryDrawWorkItem?.cancel()
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
            self.occlusionObserver = nil
        }
        guard let window else { return }
        layer?.contentsScale = window.backingScaleFactor
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,
                      self.hasUnpresentedFrame,
                      self.window?.occlusionState.contains(.visible) == true else {
                    return
                }
                self.needsDisplay = true
            }
        }
    }

    private func configureMetal(device: MTLDevice?) {
        guard let device else {
            AppLogger.rdp.error("No Metal device available")
            return
        }
        self.colorPixelFormat = .bgra8Unorm
        self.clearColor = MTLClearColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 1.0)
        self.preferredFramesPerSecond = 120
        (self.layer as? CAMetalLayer)?.presentsWithTransaction = false
        self.isPaused = true
        self.enableSetNeedsDisplay = true
        self.delegate = self
        self.registerForDraggedTypes([.fileURL])

        self.commandQueue = device.makeCommandQueue()
        if let library = device.makeDefaultLibrary(),
           let vertexFn = library.makeFunction(name: "desktopVertexShader"),
           let fragmentFn = library.makeFunction(name: "desktopFragmentShader") {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFn
            desc.fragmentFunction = fragmentFn
            desc.colorAttachments[0].pixelFormat = self.colorPixelFormat
            self.pipelineState = try? device.makeRenderPipelineState(descriptor: desc)
        } else {
            AppLogger.rdp.error("Failed to load Metal shaders")
        }
    }

    public override var acceptsFirstResponder: Bool { true }
    public override var isOpaque: Bool { true }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    public func updateRemoteCursor(_ state: RemoteCursorState) {
        remoteCursorState = state
        window?.invalidateCursorRects(for: self)
        if isMouseInside && window?.isKeyWindow == true && !isPointerOverSiblingOverlay() {
            applyCurrentCursor()
        }
    }

    public func resetRemoteCursorToDefault() {
        remoteCursorState = .defaultArrow
        window?.invalidateCursorRects(for: self)
        if isMouseInside && window?.isKeyWindow == true {
            NSCursor.arrow.set()
        }
    }

    public func syncCapsLockState(_ isOn: Bool) {
        shortcutTranslator.syncCapsLockState(isOn)
    }

    private func isPointerOverSiblingOverlay() -> Bool {
        guard let window, let contentView = window.contentView else { return false }
        let pointInWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let pointInContent = contentView.convert(pointInWindow, from: nil)
        guard let hit = contentView.hitTest(pointInContent) else { return false }
        return hit !== self && !hit.isDescendant(of: self)
    }

    private func isEventOverSiblingOverlay(_ event: NSEvent) -> Bool {
        guard let contentView = window?.contentView else { return false }
        let pointInContent = contentView.convert(event.locationInWindow, from: nil)
        guard let hit = contentView.hitTest(pointInContent) else { return false }
        return hit !== self && !hit.isDescendant(of: self)
    }

    private var activeCursorObject: NSCursor {
        switch remoteCursorState {
        case .defaultArrow:
            return .arrow
        case .hidden:
            return RemoteCursorDecoder.hiddenCursor
        case .custom(let cursor):
            return cursor
        }
    }

    private func applyCurrentCursor() {
        activeCursorObject.set()
    }

    public override func resetCursorRects() {
        addCursorRect(bounds, cursor: activeCursorObject)
    }

    public override func cursorUpdate(with event: NSEvent) {
        if isEventOverSiblingOverlay(event) {
            NSCursor.arrow.set()
            return
        }
        applyCurrentCursor()
    }

    public override func mouseEntered(with event: NSEvent) {
        isMouseInside = true
        if isEventOverSiblingOverlay(event) {
            NSCursor.arrow.set()
            return
        }
        applyCurrentCursor()
    }

    public override func mouseExited(with event: NSEvent) {
        isMouseInside = false
        NSCursor.arrow.set()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let scale = window?.backingScaleFactor {
            layer?.contentsScale = scale
        }
        if texture != nil {
            hasUnpresentedFrame = true
            needsDisplay = true
        }
    }

    // MARK: - Framebuffer Upload

    nonisolated public func attachSession(_ session: OpaquePointer?) {
        sessionHolder.set(session)
    }

    nonisolated public func markFrameDirty() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.hasUnpresentedFrame = true
            self.needsDisplay = true
        }
    }

    public func clearFrame() {
        sessionHolder.set(nil)
        remoteCursorState = .defaultArrow
        window?.invalidateCursorRects(for: self)
        retryDrawWorkItem?.cancel()
        retryDrawWorkItem = nil
        DispatchQueue.main.async { [weak self] in
            self?.texture = nil
            self?.currentRemoteSize = .zero
            self?.hasUnpresentedFrame = false
            self?.needsDisplay = true
        }
    }

    private func scheduleDeferredRedraw() {
        guard retryDrawWorkItem == nil,
              hasUnpresentedFrame,
              window?.isVisible == true,
              window?.isMiniaturized == false,
              window?.occlusionState.contains(.visible) == true else {
            return
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retryDrawWorkItem = nil
            if self.hasUnpresentedFrame {
                self.needsDisplay = true
            }
        }
        retryDrawWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016, execute: item)
    }

    // MARK: - MTKViewDelegate

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        if size.width > 0 && size.height > 0 && texture != nil {
            hasUnpresentedFrame = true
        }
        needsDisplay = true
    }

    public func draw(in view: MTKView) {
        guard let commandQueue, let pipelineState else { return }

        let hasValidSize = drawableSize.width > 0 && drawableSize.height > 0
        guard hasValidSize,
              let drawable = currentDrawable,
              let descriptor = currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            if uploadPendingTextureIfNeeded(into: nil) {
                hasUnpresentedFrame = true
            }
            if hasValidSize {
                scheduleDeferredRedraw()
            }
            return
        }

        if uploadPendingTextureIfNeeded(into: commandBuffer) {
            hasUnpresentedFrame = true
        }

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
            commandBuffer.commit()
            return
        }

        if let texture {
            let remoteSize = CGSize(width: texture.width, height: texture.height)
            let fitRect = CoordinateMapper.aspectFitRect(remoteSize: remoteSize, viewSize: bounds.size)
            let scaleX = bounds.width > 0 ? Float(fitRect.width / bounds.width) : 1.0
            let scaleY = bounds.height > 0 ? Float(fitRect.height / bounds.height) : 1.0
            var uniforms = QuadUniforms(
                scale: SIMD2<Float>(scaleX, scaleY),
                offset: .zero,
                uvOrigin: SIMD2<Float>(0, 0),
                uvSize: SIMD2<Float>(1, 1)
            )

            encoder.setRenderPipelineState(pipelineState)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<QuadUniforms>.stride, index: 0)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
        hasUnpresentedFrame = false
        retryDrawWorkItem?.cancel()
        retryDrawWorkItem = nil
    }

    @discardableResult
    private func uploadPendingTextureIfNeeded(into commandBuffer: MTLCommandBuffer?) -> Bool {
        guard let session = sessionHolder.get(), let device else {
            return false
        }

        final class UploadContext {
            let device: MTLDevice
            let stagingPool: DesktopStagingBufferPool
            var texture: MTLTexture?
            var remoteSize: CGSize = .zero
            var stagingBuffer: MTLBuffer?
            var destOrigin = MTLOrigin(x: 0, y: 0, z: 0)
            var copySize = MTLSize(width: 0, height: 0, depth: 1)
            var sourceBytesPerRow = 0

            init(device: MTLDevice, stagingPool: DesktopStagingBufferPool, texture: MTLTexture?) {
                self.device = device
                self.stagingPool = stagingPool
                self.texture = texture
            }
        }

        let ctx = UploadContext(device: device, stagingPool: stagingPool, texture: texture)
        let rawCtx = Unmanaged.passUnretained(ctx).toOpaque()

        let updated = wim_rdp_consume_dirty_framebuffer(session, { rawPtr, pixels, w, h, stride, dx, dy, dw, dh, fullRefresh in
            guard let rawPtr, let pixels, w > 0, h > 0, stride > 0 else { return }
            let upload = Unmanaged<UploadContext>.fromOpaque(rawPtr).takeUnretainedValue()
            let width = Int(w)
            let height = Int(h)
            let rowBytes = Int(stride)
            guard rowBytes >= width * 4, width <= 16384, height <= 16384 else { return }

            var didRecreate = false
            if upload.texture == nil || upload.texture?.width != width || upload.texture?.height != height {
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm,
                    width: width,
                    height: height,
                    mipmapped: false
                )
                desc.usage = [.shaderRead]
                desc.storageMode = .private
                upload.texture = upload.device.makeTexture(descriptor: desc)
                didRecreate = true
            }

            guard upload.texture != nil else { return }
            upload.remoteSize = CGSize(width: width, height: height)

            let copyX: Int
            let copyY: Int
            let copyW: Int
            let copyH: Int
            if didRecreate || fullRefresh {
                copyX = 0
                copyY = 0
                copyW = width
                copyH = height
            } else if dw > 0 && dh > 0 {
                let dirtyX = Int(dx)
                let dirtyY = Int(dy)
                let dirtyW = Int(dw)
                let dirtyH = Int(dh)
                guard dirtyX >= 0, dirtyY >= 0,
                      dirtyX + dirtyW <= width,
                      dirtyY + dirtyH <= height else {
                    return
                }
                copyX = dirtyX
                copyY = dirtyY
                copyW = dirtyW
                copyH = dirtyH
            } else {
                return
            }

            let packedBytesPerRow = copyW * 4
            let neededBytes = packedBytesPerRow * copyH
            guard neededBytes > 0,
                  let staging = upload.stagingPool.acquire(device: upload.device, minBytes: neededBytes) else {
                return
            }
            let dstBase = staging.contents()
            for row in 0..<copyH {
                let srcPtr = pixels.advanced(by: (copyY + row) * rowBytes + copyX * 4)
                let dstPtr = dstBase.advanced(by: row * packedBytesPerRow)
                memcpy(dstPtr, srcPtr, packedBytesPerRow)
            }
            upload.stagingBuffer = staging
            upload.destOrigin = MTLOrigin(x: copyX, y: copyY, z: 0)
            upload.copySize = MTLSize(width: copyW, height: copyH, depth: 1)
            upload.sourceBytesPerRow = packedBytesPerRow
        }, rawCtx)

        if updated {
            let isStandaloneCommandBuffer = (commandBuffer == nil)
            if let staging = ctx.stagingBuffer,
               let tex = ctx.texture,
               ctx.copySize.width > 0,
               ctx.copySize.height > 0,
               let targetCmdBuffer = commandBuffer ?? commandQueue?.makeCommandBuffer(),
               let blit = targetCmdBuffer.makeBlitCommandEncoder() {
                blit.copy(
                    from: staging,
                    sourceOffset: 0,
                    sourceBytesPerRow: ctx.sourceBytesPerRow,
                    sourceBytesPerImage: ctx.sourceBytesPerRow * ctx.copySize.height,
                    sourceSize: ctx.copySize,
                    to: tex,
                    destinationSlice: 0,
                    destinationLevel: 0,
                    destinationOrigin: ctx.destOrigin
                )
                blit.endEncoding()
                let pool = stagingPool
                targetCmdBuffer.addCompletedHandler { _ in
                    pool.release(staging)
                }
                if isStandaloneCommandBuffer {
                    targetCmdBuffer.commit()
                }
                texture = tex
                if ctx.remoteSize.width > 0 && ctx.remoteSize.height > 0 {
                    currentRemoteSize = ctx.remoteSize
                }
                return true
            } else if let staging = ctx.stagingBuffer {
                stagingPool.release(staging)
            }
        }
        return false
    }

    // MARK: - Keyboard Handling

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let action = shortcutTranslator.handleKeyDown(
            keyCode: event.keyCode,
            modifiers: event.modifierFlags,
            shortcutMappingEnabled: shortcutMappingEnabled
        )
        switch action {
        case .passToMacOS:
            return false
        case .handled(let events):
            inputDelegate?.desktopView(self, sendScancodeEvents: events)
            return true
        case .ignored:
            return true
        }
    }

    public override func keyDown(with event: NSEvent) {
        let action = shortcutTranslator.handleKeyDown(
            keyCode: event.keyCode,
            modifiers: event.modifierFlags,
            shortcutMappingEnabled: shortcutMappingEnabled
        )
        switch action {
        case .passToMacOS:
            super.keyDown(with: event)
        case .handled(let events):
            inputDelegate?.desktopView(self, sendScancodeEvents: events)
        case .ignored:
            break
        }
    }

    public override func keyUp(with event: NSEvent) {
        let action = shortcutTranslator.handleKeyUp(keyCode: event.keyCode, modifiers: event.modifierFlags)
        switch action {
        case .passToMacOS:
            super.keyUp(with: event)
        case .handled(let events):
            inputDelegate?.desktopView(self, sendScancodeEvents: events)
        case .ignored:
            break
        }
    }

    public override func flagsChanged(with event: NSEvent) {
        let events = shortcutTranslator.handleFlagsChanged(
            keyCode: event.keyCode,
            modifiers: event.modifierFlags
        )
        if !events.isEmpty {
            inputDelegate?.desktopView(self, sendScancodeEvents: events)
        }
    }

    // MARK: - Mouse & Trackpad Handling

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendMouse(event: event, flags: RDPPointerFlags.down | RDPPointerFlags.button1)
    }

    public override func mouseUp(with event: NSEvent) {
        sendMouse(event: event, flags: RDPPointerFlags.button1)
    }

    public override func mouseDragged(with event: NSEvent) {
        sendMouse(event: event, flags: RDPPointerFlags.move)
    }

    public override func mouseMoved(with event: NSEvent) {
        if isEventOverSiblingOverlay(event) {
            NSCursor.arrow.set()
            return
        }
        sendMouse(event: event, flags: RDPPointerFlags.move)
    }

    public override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendMouse(event: event, flags: RDPPointerFlags.down | RDPPointerFlags.button2)
    }

    public override func rightMouseUp(with event: NSEvent) {
        sendMouse(event: event, flags: RDPPointerFlags.button2)
    }

    public override func rightMouseDragged(with event: NSEvent) {
        sendMouse(event: event, flags: RDPPointerFlags.move)
    }

    public override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        switch event.buttonNumber {
        case 3:
            sendExtendedMouse(event: event, flags: RDPPointerFlags.down | RDPPointerFlags.xButton1)
        case 4:
            sendExtendedMouse(event: event, flags: RDPPointerFlags.down | RDPPointerFlags.xButton2)
        default:
            sendMouse(event: event, flags: RDPPointerFlags.down | RDPPointerFlags.button3)
        }
    }

    public override func otherMouseUp(with event: NSEvent) {
        switch event.buttonNumber {
        case 3:
            sendExtendedMouse(event: event, flags: RDPPointerFlags.xButton1)
        case 4:
            sendExtendedMouse(event: event, flags: RDPPointerFlags.xButton2)
        default:
            sendMouse(event: event, flags: RDPPointerFlags.button3)
        }
    }

    public override func otherMouseDragged(with event: NSEvent) {
        sendMouse(event: event, flags: RDPPointerFlags.move)
    }

    public override func magnify(with event: NSEvent) {
        guard let coords = mappedWheelCoordinates(for: event),
              event.magnification.isFinite else { return }
        magnifyAccumulator += event.magnification
        let threshold: CGFloat = 0.08
        let maxStepsPerEvent = 6
        let ctrlHeld = shortcutTranslator.pressedScancodes.contains(.lCtrl) ||
            shortcutTranslator.pressedScancodes.contains(.rCtrl)

        var emitted = 0
        while abs(magnifyAccumulator) >= threshold, emitted < maxStepsPerEvent {
            let zoomIn = magnifyAccumulator > 0
            magnifyAccumulator -= (zoomIn ? threshold : -threshold)
            if !ctrlHeld {
                inputDelegate?.desktopView(self, sendScancodeEvents: [RDPKeyEvent(scancode: .lCtrl, isDown: true)])
            }
            emitWheel(delta: zoomIn ? 120 : -120, horizontal: false, x: coords.x, y: coords.y)
            if !ctrlHeld {
                inputDelegate?.desktopView(self, sendScancodeEvents: [RDPKeyEvent(scancode: .lCtrl, isDown: false)])
            }
            emitted += 1
        }
        if emitted == maxStepsPerEvent && abs(magnifyAccumulator) >= threshold {
            magnifyAccumulator = magnifyAccumulator > 0 ? threshold * 0.5 : -threshold * 0.5
        }

        if event.phase == .ended || event.phase == .cancelled {
            magnifyAccumulator = 0
        }
    }

    public override func scrollWheel(with event: NSEvent) {
        guard let coords = mappedWheelCoordinates(for: event),
              event.scrollingDeltaX.isFinite,
              event.scrollingDeltaY.isFinite else { return }
        if event.hasPreciseScrollingDeltas {
            let stepThreshold: CGFloat = 6.0
            let wheelStep = 40
            let maxStepsPerEvent = 6
            scrollAccumulatorY += event.scrollingDeltaY
            scrollAccumulatorX += event.scrollingDeltaX

            var emittedY = 0
            while abs(scrollAccumulatorY) >= stepThreshold, emittedY < maxStepsPerEvent {
                let step = scrollAccumulatorY > 0 ? wheelStep : -wheelStep
                scrollAccumulatorY -= (scrollAccumulatorY > 0 ? stepThreshold : -stepThreshold)
                emitWheel(delta: step, horizontal: false, x: coords.x, y: coords.y)
                emittedY += 1
            }
            if emittedY == maxStepsPerEvent && abs(scrollAccumulatorY) >= stepThreshold {
                scrollAccumulatorY = scrollAccumulatorY > 0 ? stepThreshold * 0.5 : -stepThreshold * 0.5
            }

            var emittedX = 0
            while abs(scrollAccumulatorX) >= stepThreshold, emittedX < maxStepsPerEvent {
                let step = scrollAccumulatorX > 0 ? -wheelStep : wheelStep
                scrollAccumulatorX -= (scrollAccumulatorX > 0 ? stepThreshold : -stepThreshold)
                emitWheel(delta: step, horizontal: true, x: coords.x, y: coords.y)
                emittedX += 1
            }
            if emittedX == maxStepsPerEvent && abs(scrollAccumulatorX) >= stepThreshold {
                scrollAccumulatorX = scrollAccumulatorX > 0 ? stepThreshold * 0.5 : -stepThreshold * 0.5
            }

            if event.phase == .ended || event.phase == .cancelled {
                scrollAccumulatorX = 0
                scrollAccumulatorY = 0
            }
        } else {
            if abs(event.scrollingDeltaY) > 0.01 {
                emitWheel(delta: event.scrollingDeltaY > 0 ? 120 : -120, horizontal: false, x: coords.x, y: coords.y)
            }
            if abs(event.scrollingDeltaX) > 0.01 {
                emitWheel(delta: event.scrollingDeltaX > 0 ? -120 : 120, horizontal: true, x: coords.x, y: coords.y)
            }
        }
    }

    private func mappedWheelCoordinates(for event: NSEvent) -> (x: UInt16, y: UInt16)? {
        guard currentRemoteSize.width > 0, currentRemoteSize.height > 0 else {
            return nil
        }
        let localPoint = convert(event.locationInWindow, from: nil)
        guard let mapped = CoordinateMapper.mapPoint(
            viewPoint: localPoint,
            viewSize: bounds.size,
            remoteSize: currentRemoteSize,
            isFlipped: isFlipped
        ) else {
            return nil
        }
        return (UInt16(clamping: mapped.x), UInt16(clamping: mapped.y))
    }

    private func emitWheel(delta: Int, horizontal: Bool, x: UInt16, y: UInt16) {
        let magnitude = UInt16(min(abs(delta), 0xFF))
        var flags: UInt16 = horizontal ? RDPPointerFlags.hwWheel : RDPPointerFlags.wheel
        if delta < 0 {
            flags |= RDPPointerFlags.wheelNegative
            flags |= UInt16((0x100 - Int(magnitude)) & 0xFF)
        } else {
            flags |= magnitude
        }
        inputDelegate?.desktopView(self, sendWheelFlags: flags, x: x, y: y)
    }

    // MARK: - Finder Drag & Drop

    private func canAcceptFileDrag(_ sender: any NSDraggingInfo) -> Bool {
        sender.draggingPasteboard.canReadObject(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        )
    }

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard canAcceptFileDrag(sender) else { return [] }
        wantsLayer = true
        layer?.borderWidth = 3
        layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.75).cgColor
        return .copy
    }

    public override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        canAcceptFileDrag(sender) ? .copy : []
    }

    public override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        layer?.borderWidth = 0
    }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        layer?.borderWidth = 0
        let urls = (sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL])?.filter(\.isFileURL) ?? []
        guard !urls.isEmpty else { return false }

        let localPoint = convert(sender.draggingLocation, from: nil)
        let remotePoint = mappedRemotePoint(fromLocalPoint: localPoint)
        inputDelegate?.desktopView(self, didDropFiles: urls, at: remotePoint)
        return true
    }

    private func mappedRemotePoint(fromLocalPoint localPoint: NSPoint) -> (x: UInt16, y: UInt16)? {
        guard currentRemoteSize.width > 0, currentRemoteSize.height > 0 else { return nil }
        guard let mapped = CoordinateMapper.mapPoint(
            viewPoint: localPoint,
            viewSize: bounds.size,
            remoteSize: currentRemoteSize,
            isFlipped: isFlipped
        ) else { return nil }
        return (UInt16(clamping: mapped.x), UInt16(clamping: mapped.y))
    }

    private func sendMouse(event: NSEvent, flags: UInt16) {
        let localPoint = convert(event.locationInWindow, from: nil)
        guard let mapped = mappedRemotePoint(fromLocalPoint: localPoint) else { return }

        inputDelegate?.desktopView(
            self,
            sendMouseFlags: flags,
            x: mapped.x,
            y: mapped.y
        )
    }

    private func sendExtendedMouse(event: NSEvent, flags: UInt16) {
        let localPoint = convert(event.locationInWindow, from: nil)
        guard let mapped = mappedRemotePoint(fromLocalPoint: localPoint) else { return }

        inputDelegate?.desktopView(
            self,
            sendExtendedMouseFlags: flags,
            x: mapped.x,
            y: mapped.y
        )
    }
}
