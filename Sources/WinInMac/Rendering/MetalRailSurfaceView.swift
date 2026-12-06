import AppKit
import MetalKit
import RDPBridge

@MainActor
public protocol MetalRailSurfaceViewDelegate: AnyObject {
    func railSurfaceView(_ view: MetalRailSurfaceView, sendScancodeEvents events: [RDPKeyEvent])
    func railSurfaceView(_ view: MetalRailSurfaceView, sendMouseFlags flags: UInt16, x: UInt16, y: UInt16)
    func railSurfaceView(_ view: MetalRailSurfaceView, sendExtendedMouseFlags flags: UInt16, x: UInt16, y: UInt16)
    func railSurfaceView(_ view: MetalRailSurfaceView, sendWheelFlags flags: UInt16, x: UInt16, y: UInt16)
    func railSurfaceView(_ view: MetalRailSurfaceView, didDropFiles urls: [URL], at remotePoint: (x: UInt16, y: UInt16)?)
}

public struct DirtyUploadResult {
    public let dirtyRect: CGRect
    public let fullRefresh: Bool
}

private final class RailStagingBufferPool: @unchecked Sendable {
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

@MainActor
public final class SharedMetalFramebuffer {
    public let device: MTLDevice?
    public let commandQueue: MTLCommandQueue?
    public let pipelineState: MTLRenderPipelineState?
    public private(set) var texture: MTLTexture?
    public private(set) var remoteDesktopSize: CGSize = .zero
    private nonisolated let stagingPool = RailStagingBufferPool()

    public init() {
        let dev = MTLCreateSystemDefaultDevice()
        self.device = dev
        self.commandQueue = dev?.makeCommandQueue()
        if let dev,
           let library = dev.makeDefaultLibrary(),
           let vertexFn = library.makeFunction(name: "desktopVertexShader"),
           let fragmentFn = library.makeFunction(name: "desktopFragmentShader") {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vertexFn
            desc.fragmentFunction = fragmentFn
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            self.pipelineState = try? dev.makeRenderPipelineState(descriptor: desc)
        } else {
            self.pipelineState = nil
            AppLogger.rdp.error("Failed to initialize shared Metal RAIL pipeline")
        }
    }

    @discardableResult
    public func uploadPendingFrame(from session: OpaquePointer?) -> DirtyUploadResult? {
        guard let session, let device, let commandQueue else { return nil }

        final class UploadBox {
            let device: MTLDevice
            let stagingPool: RailStagingBufferPool
            var texture: MTLTexture?
            var remoteSize: CGSize = .zero
            var dirtyRect: CGRect = .zero
            var fullRefresh: Bool = false
            var stagingBuffer: MTLBuffer?
            var destOrigin = MTLOrigin(x: 0, y: 0, z: 0)
            var copySize = MTLSize(width: 0, height: 0, depth: 1)
            var sourceBytesPerRow = 0

            init(device: MTLDevice, stagingPool: RailStagingBufferPool, texture: MTLTexture?) {
                self.device = device
                self.stagingPool = stagingPool
                self.texture = texture
            }
        }

        let box = UploadBox(device: device, stagingPool: stagingPool, texture: texture)
        let rawBox = Unmanaged.passUnretained(box).toOpaque()

        let updated = wim_rdp_consume_dirty_framebuffer(session, { rawPtr, pixels, w, h, stride, dx, dy, dw, dh, fullRefresh in
            guard let rawPtr, let pixels, w > 0, h > 0, stride > 0 else { return }
            let upload = Unmanaged<UploadBox>.fromOpaque(rawPtr).takeUnretainedValue()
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
                upload.fullRefresh = true
                upload.dirtyRect = CGRect(x: 0, y: 0, width: width, height: height)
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
                upload.fullRefresh = false
                upload.dirtyRect = CGRect(x: dirtyX, y: dirtyY, width: dirtyW, height: dirtyH)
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
        }, rawBox)

        if updated {
            if let staging = box.stagingBuffer,
               let tex = box.texture,
               box.copySize.width > 0,
               box.copySize.height > 0,
               let cmdBuffer = commandQueue.makeCommandBuffer(),
               let blit = cmdBuffer.makeBlitCommandEncoder() {
                blit.copy(
                    from: staging,
                    sourceOffset: 0,
                    sourceBytesPerRow: box.sourceBytesPerRow,
                    sourceBytesPerImage: box.sourceBytesPerRow * box.copySize.height,
                    sourceSize: box.copySize,
                    to: tex,
                    destinationSlice: 0,
                    destinationLevel: 0,
                    destinationOrigin: box.destOrigin
                )
                blit.endEncoding()
                let pool = stagingPool
                cmdBuffer.addCompletedHandler { _ in
                    pool.release(staging)
                }
                cmdBuffer.commit()
                texture = tex
                if box.remoteSize.width > 0 && box.remoteSize.height > 0 {
                    remoteDesktopSize = box.remoteSize
                }
                return DirtyUploadResult(dirtyRect: box.dirtyRect, fullRefresh: box.fullRefresh)
            } else if let staging = box.stagingBuffer {
                stagingPool.release(staging)
            }
        }
        return nil
    }

    public func reset() {
        texture = nil
        remoteDesktopSize = .zero
    }
}

public final class MetalRailSurfaceView: MTKView, MTKViewDelegate {
    private enum PointerFlags {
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

    private struct QuadUniforms {
        var scale: SIMD2<Float>
        var offset: SIMD2<Float>
        var uvOrigin: SIMD2<Float>
        var uvSize: SIMD2<Float>
    }

    public let windowId: UInt32
    public var remoteWindowRect: CGRect = .zero {
        didSet {
            hasUnpresentedFrame = true
            needsDisplay = true
        }
    }
    public var shortcutMappingEnabled: Bool = true
    public weak var inputDelegate: MetalRailSurfaceViewDelegate?

    private let sharedFramebuffer: SharedMetalFramebuffer
    private let shortcutTranslator: ShortcutTranslator
    private var trackingArea: NSTrackingArea?
    private var scrollAccumulatorY: CGFloat = 0
    private var scrollAccumulatorX: CGFloat = 0
    private var magnifyAccumulator: CGFloat = 0
    private var remoteCursorState: RemoteCursorState = .defaultArrow
    private var isMouseInside: Bool = false
    private var hasUnpresentedFrame: Bool = false
    private var retryDrawWorkItem: DispatchWorkItem?
    nonisolated(unsafe) private var occlusionObserver: NSObjectProtocol?

    public init(
        frame frameRect: NSRect,
        windowId: UInt32,
        sharedFramebuffer: SharedMetalFramebuffer,
        shortcutTranslator: ShortcutTranslator
    ) {
        self.windowId = windowId
        self.sharedFramebuffer = sharedFramebuffer
        self.shortcutTranslator = shortcutTranslator
        super.init(frame: frameRect, device: sharedFramebuffer.device)

        self.colorPixelFormat = .bgra8Unorm
        self.clearColor = MTLClearColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.0)
        self.layer?.isOpaque = false
        self.preferredFramesPerSecond = 120
        (self.layer as? CAMetalLayer)?.presentsWithTransaction = false
        self.isPaused = true
        self.enableSetNeedsDisplay = true
        self.delegate = self
        self.registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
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
        if let window {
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
        } else {
            resetMouseInsideState()
        }
    }

    public override func viewDidHide() {
        super.viewDidHide()
        resetMouseInsideState()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let scale = window?.backingScaleFactor {
            layer?.contentsScale = scale
        }
        if sharedFramebuffer.texture != nil {
            hasUnpresentedFrame = true
            needsDisplay = true
        }
    }

    public override var acceptsFirstResponder: Bool { true }
    public override var isOpaque: Bool { false }

    public func markSharedFrameDirty() {
        hasUnpresentedFrame = true
        needsDisplay = true
    }

    public func resetMouseInsideState() {
        let wasInside = isMouseInside
        isMouseInside = false
        if wasInside && NSApp.isActive && !isPointerOverAnotherRailWindow() {
            NSCursor.arrow.set()
        }
    }

    private func isTopmostWindowUnderPointer() -> Bool {
        guard let window, window.isVisible, !window.isMiniaturized else { return false }
        let topNumber = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
        return topNumber == window.windowNumber
    }

    private func isPointerOverAnotherRailWindow() -> Bool {
        let topNumber = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
        guard topNumber > 0,
              let topWin = NSApp.window(withWindowNumber: topNumber) else {
            return false
        }
        return topWin !== self.window && topWin.className.contains("RailNativeWindow")
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInActiveApp, .mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    public func updateRemoteCursor(_ state: RemoteCursorState) {
        remoteCursorState = state
        window?.invalidateCursorRects(for: self)
        if isMouseInside && NSApp.isActive && isTopmostWindowUnderPointer() {
            applyCurrentCursor()
        }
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
        guard isTopmostWindowUnderPointer() else { return }
        applyCurrentCursor()
    }

    public override func mouseEntered(with event: NSEvent) {
        isMouseInside = true
        guard isTopmostWindowUnderPointer() else { return }
        applyCurrentCursor()
    }

    public override func mouseExited(with event: NSEvent) {
        isMouseInside = false
        if !isPointerOverAnotherRailWindow() {
            NSCursor.arrow.set()
        }
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        if size.width > 0 && size.height > 0 && sharedFramebuffer.texture != nil {
            hasUnpresentedFrame = true
        }
        needsDisplay = true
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

    public func draw(in view: MTKView) {
        guard drawableSize.width > 0,
              drawableSize.height > 0,
              let commandQueue = sharedFramebuffer.commandQueue,
              let pipelineState = sharedFramebuffer.pipelineState,
              let drawable = currentDrawable,
              let descriptor = currentRenderPassDescriptor,
              let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) else {
            if drawableSize.width > 0 && drawableSize.height > 0 {
                scheduleDeferredRedraw()
            }
            return
        }

        if let texture = sharedFramebuffer.texture,
           remoteWindowRect.width > 0,
           remoteWindowRect.height > 0 {
            let desktopSize = CGSize(width: texture.width, height: texture.height)
            let clamped = RailCoordinateMapper.clampedRemoteRect(
                for: remoteWindowRect,
                in: desktopSize
            )
            if clamped.width > 0, clamped.height > 0 {
                let uv = RailCoordinateMapper.metalUVRect(
                    forRemoteRect: remoteWindowRect,
                    remoteDesktopSize: desktopSize
                )
                var uniforms = QuadUniforms(
                    scale: SIMD2<Float>(1.0, 1.0),
                    offset: .zero,
                    uvOrigin: uv.origin,
                    uvSize: uv.size
                )
                encoder.setRenderPipelineState(pipelineState)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<QuadUniforms>.stride, index: 0)
                encoder.setFragmentTexture(texture, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
        }

        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
        hasUnpresentedFrame = false
        retryDrawWorkItem?.cancel()
        retryDrawWorkItem = nil
    }

    // MARK: - Keyboard Input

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
            inputDelegate?.railSurfaceView(self, sendScancodeEvents: events)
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
            inputDelegate?.railSurfaceView(self, sendScancodeEvents: events)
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
            inputDelegate?.railSurfaceView(self, sendScancodeEvents: events)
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
            inputDelegate?.railSurfaceView(self, sendScancodeEvents: events)
        }
    }

    // MARK: - Mouse & Trackpad Input

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendMouse(event: event, flags: PointerFlags.down | PointerFlags.button1)
    }

    public override func mouseUp(with event: NSEvent) {
        sendMouse(event: event, flags: PointerFlags.button1)
    }

    public override func mouseDragged(with event: NSEvent) {
        sendMouse(event: event, flags: PointerFlags.move)
    }

    public override func mouseMoved(with event: NSEvent) {
        sendMouse(event: event, flags: PointerFlags.move)
    }

    public override func rightMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        sendMouse(event: event, flags: PointerFlags.down | PointerFlags.button2)
    }

    public override func rightMouseUp(with event: NSEvent) {
        sendMouse(event: event, flags: PointerFlags.button2)
    }

    public override func rightMouseDragged(with event: NSEvent) {
        sendMouse(event: event, flags: PointerFlags.move)
    }

    public override func otherMouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        switch event.buttonNumber {
        case 3:
            sendExtendedMouse(event: event, flags: PointerFlags.down | PointerFlags.xButton1)
        case 4:
            sendExtendedMouse(event: event, flags: PointerFlags.down | PointerFlags.xButton2)
        default:
            sendMouse(event: event, flags: PointerFlags.down | PointerFlags.button3)
        }
    }

    public override func otherMouseUp(with event: NSEvent) {
        switch event.buttonNumber {
        case 3:
            sendExtendedMouse(event: event, flags: PointerFlags.xButton1)
        case 4:
            sendExtendedMouse(event: event, flags: PointerFlags.xButton2)
        default:
            sendMouse(event: event, flags: PointerFlags.button3)
        }
    }

    public override func otherMouseDragged(with event: NSEvent) {
        sendMouse(event: event, flags: PointerFlags.move)
    }

    public override func magnify(with event: NSEvent) {
        guard let coords = mappedCoordinates(for: event),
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
                inputDelegate?.railSurfaceView(self, sendScancodeEvents: [RDPKeyEvent(scancode: .lCtrl, isDown: true)])
            }
            emitWheel(delta: zoomIn ? 120 : -120, horizontal: false, x: coords.x, y: coords.y)
            if !ctrlHeld {
                inputDelegate?.railSurfaceView(self, sendScancodeEvents: [RDPKeyEvent(scancode: .lCtrl, isDown: false)])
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
        guard let coords = mappedCoordinates(for: event),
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

    private func mappedCoordinates(for event: NSEvent) -> (x: UInt16, y: UInt16)? {
        let desktopSize = sharedFramebuffer.remoteDesktopSize
        guard desktopSize.width > 0, desktopSize.height > 0 else { return nil }
        let localPoint = convert(event.locationInWindow, from: nil)
        guard let mapped = RailCoordinateMapper.remotePoint(
            fromLocalViewPoint: localPoint,
            viewSize: bounds.size,
            remoteWindowRect: remoteWindowRect,
            remoteDesktopSize: desktopSize,
            isFlipped: isFlipped
        ) else {
            return nil
        }
        return (UInt16(clamping: mapped.x), UInt16(clamping: mapped.y))
    }

    private func emitWheel(delta: Int, horizontal: Bool, x: UInt16, y: UInt16) {
        let magnitude = UInt16(min(abs(delta), 0xFF))
        var flags: UInt16 = horizontal ? PointerFlags.hwWheel : PointerFlags.wheel
        if delta < 0 {
            flags |= PointerFlags.wheelNegative
            flags |= UInt16((0x100 - Int(magnitude)) & 0xFF)
        } else {
            flags |= magnitude
        }
        inputDelegate?.railSurfaceView(self, sendWheelFlags: flags, x: x, y: y)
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
        let desktopSize = sharedFramebuffer.remoteDesktopSize
        let mappedPoint: (x: UInt16, y: UInt16)?
        if desktopSize.width > 0 && desktopSize.height > 0,
           let m = RailCoordinateMapper.remotePoint(
               fromLocalViewPoint: localPoint,
               viewSize: bounds.size,
               remoteWindowRect: remoteWindowRect,
               remoteDesktopSize: desktopSize,
               isFlipped: isFlipped
           ) {
            mappedPoint = (UInt16(clamping: m.x), UInt16(clamping: m.y))
        } else {
            mappedPoint = nil
        }
        inputDelegate?.railSurfaceView(self, didDropFiles: urls, at: mappedPoint)
        return true
    }

    private func sendMouse(event: NSEvent, flags: UInt16) {
        guard let coords = mappedCoordinates(for: event) else { return }
        inputDelegate?.railSurfaceView(self, sendMouseFlags: flags, x: coords.x, y: coords.y)
    }

    private func sendExtendedMouse(event: NSEvent, flags: UInt16) {
        guard let coords = mappedCoordinates(for: event) else { return }
        inputDelegate?.railSurfaceView(self, sendExtendedMouseFlags: flags, x: coords.x, y: coords.y)
    }
}
