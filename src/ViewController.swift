/*
View controller that connects the host app renderer to a display.
*/

import UIKit
import Metal
import MetalKit
import ARKit
import QuartzCore

struct CameraPose2D: Equatable {
    let x: Float
    let y: Float
    let theta: Float
}

extension MTKView: RenderDestinationProvider {
}

class ViewController: UIViewController, MTKViewDelegate, ARSessionDelegate {
    private let metalView = MTKView(frame: .zero)
    private let defaultOverlayReferenceDepthMeters: Float = 2.5
    private lazy var overlayReferenceDepthMeters: Float = {
        readInfoPlistFloat(key: "OverlayReferenceDepthMeters", defaultValue: defaultOverlayReferenceDepthMeters)
    }()
    private let emissionIntervalSeconds: CFTimeInterval = 0.05
    private var lastEmissionTime: CFTimeInterval = 0
    private var socketClient: SocketStreamClient?
    private var socketEventTask: Task<Void, Never>?
    private var hasLoggedMissingSocketURL = false
    private var isStreamingPaused = false

    var onCameraPoseUpdate: ((CameraPose2D) -> Void)?
    var onStreamingStatusUpdate: ((String) -> Void)?

    var session: ARSession!
    var configuration = ARWorldTrackingConfiguration()
    var renderer: Renderer!
    
    override func loadView() {
        view = metalView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        
        // Set this view controller as the session's delegate.
        session = ARSession()
        session.delegate = self
        
        // Set the view to use the default device.
        metalView.device = MTLCreateSystemDefaultDevice()
        metalView.backgroundColor = UIColor.clear
        metalView.delegate = self
        
        guard metalView.device != nil else {
            print("Metal is not supported on this device")
            return
        }

        // Configure the renderer to draw to the view.
        renderer = Renderer(session: session, metalDevice: metalView.device!, renderDestination: metalView)
        renderer.overlayReferenceDepthMeters = overlayReferenceDepthMeters
        
        // Schedule the screen to be drawn for the first time.
        renderer.drawRectResized(size: metalView.bounds.size)

        setupSocketClientIfConfigured()
        startSocketEventListenerIfNeeded()
        
    }
    
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)

        configuration.frameSemantics = .smoothedSceneDepth
        if isStreamingPaused {
            session.pause()
        } else {
            session.run(configuration)
        }
        
        // The screen shouldn't dim during AR experiences.
        UIApplication.shared.isIdleTimerDisabled = true
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)

        session.pause()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    // MARK: - MTKViewDelegate
    
    // Called whenever view changes orientation or size.
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // Schedule the screen to be redrawn at the new size.
        renderer.drawRectResized(size: size)
    }
    
    // Implements the main rendering loop.
    func draw(in view: MTKView) {
        renderer.update()
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard !isStreamingPaused else {
            return
        }

        let transform = frame.camera.transform
        let position = transform.columns.3
        let forward = simd_float3(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z)
        let theta = atan2(forward.x, forward.z)
        let pose = CameraPose2D(x: position.x, y: -position.z, theta: theta)

        DispatchQueue.main.async { [weak self] in
            self?.onCameraPoseUpdate?(pose)
        }

        publishStreamingStatus(for: socketClient?.connectionState)

        let now = CACurrentMediaTime()
        guard now - lastEmissionTime >= emissionIntervalSeconds else {
            return
        }
        lastEmissionTime = now

        emitDepthGridPayload(frame: frame, pose: pose)
    }

    private func setupSocketClientIfConfigured() {
        guard
            let rawURL = Bundle.main.object(forInfoDictionaryKey: "SocketServerURL") as? String,
            let serverURL = URL(string: rawURL)
        else {
            if !hasLoggedMissingSocketURL {
                hasLoggedMissingSocketURL = true
                print("Socket emission disabled: set Info.plist key 'SocketServerURL' to enable depthGrid streaming.")
            }
            publishStreamingStatus(message: "Disabled")
            return
        }

        let config = SocketServerConfiguration(serverURL: serverURL)
        let client = SocketStreamClient(configuration: config)
        socketClient = client
        publishStreamingStatus(message: "Connecting")
        client.connect()
    }

    private func startSocketEventListenerIfNeeded() {
        guard let socketClient else {
            return
        }

        socketEventTask?.cancel()
        socketEventTask = Task { [weak self] in
            for await event in socketClient.eventStream() {
                self?.handleSocketEvent(event)
            }
        }
    }

    @MainActor
    private func handleSocketEvent(_ event: SocketStreamClient.IncomingEvent) {
        switch event.name.lowercased() {
        case "pause":
            pauseStreaming()
        case "emergency_stop": // Reset tracking on estop
            resetStreamingSession()
        case "connect", "disconnect", "error":
            publishStreamingStatus(for: socketClient?.connectionState)
        default:
            break
        }
    }

    @MainActor
    private func pauseStreaming() {
        isStreamingPaused = true
        lastEmissionTime = 0
        session.pause()
        publishStreamingStatus(message: "Paused")
    }

    @MainActor
    private func resetStreamingSession() {
        isStreamingPaused = false
        lastEmissionTime = 0
        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        publishStreamingStatus(for: socketClient?.connectionState)
    }

    private func emitDepthGridPayload(frame: ARFrame, pose: CameraPose2D) {
        guard !isStreamingPaused else {
            return
        }

        guard let grid = makeCameraRelativeDepthGrid(
            frame: frame
        ) else {
            return
        }

        let cols = grid.first?.count ?? 0
        let rows = grid.count

        let payload: [String: Any] = [
            "timestamp": Int64(Date().timeIntervalSince1970 * 1_000_000), // microseconds since epoch
            "camera": [
                "x": pose.x,
                "y": pose.y,
                "theta": pose.theta
            ],
            "grid": [
                "cols": cols,
                "rows": rows,
                "values": grid
            ]
        ]

        socketClient?.emit(event: "lidar", payload: [payload])
        if socketClient?.isConnected == true {
            publishStreamingStatus(message: "Streaming 20 Hz")
        }
    }

    private func makeCameraRelativeDepthGrid(
        frame: ARFrame
    ) -> [[Float]]? {
        guard let sceneDepth = frame.smoothedSceneDepth ?? frame.sceneDepth else {
            return nil
        }

        let depthMap = sceneDepth.depthMap
        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(depthMap) else {
            return nil
        }

        let depthWidth = CVPixelBufferGetWidth(depthMap)
        let depthHeight = CVPixelBufferGetHeight(depthMap)
        let stride = CVPixelBufferGetBytesPerRow(depthMap) / MemoryLayout<Float32>.size
        let buffer = baseAddress.assumingMemoryBound(to: Float32.self)

        var values = Array(repeating: Array(repeating: Float(0), count: depthWidth), count: depthHeight)

        for yIndex in 0..<depthHeight {
            let rowOffset = yIndex * stride
            for xIndex in 0..<depthWidth {
                let depth = buffer[rowOffset + xIndex]
                values[yIndex][xIndex] = depth.isFinite && depth > 0 ? depth : 0
            }
        }

        return values
    }

    private func publishStreamingStatus(for connectionState: SocketStreamClient.ConnectionState?) {
        if isStreamingPaused {
            publishStreamingStatus(message: "Paused")
            return
        }

        switch connectionState {
        case .connected:
            publishStreamingStatus(message: "Streaming 20 Hz")
        case .connecting:
            publishStreamingStatus(message: "Connecting")
        case .disconnected:
            publishStreamingStatus(message: "Disconnected")
        case .error(let message):
            publishStreamingStatus(message: "Error: \(message)")
        case .none:
            break
        }
    }

    private func publishStreamingStatus(message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onStreamingStatusUpdate?(message)
        }
    }

    private func readInfoPlistFloat(key: String, defaultValue: Float) -> Float {
        if let number = Bundle.main.object(forInfoDictionaryKey: key) as? NSNumber {
            let value = number.floatValue
            return value > 0 ? value : defaultValue
        }

        if let stringValue = Bundle.main.object(forInfoDictionaryKey: key) as? String,
           let value = Float(stringValue),
           value > 0 {
            return value
        }

        return defaultValue
    }

    deinit {
        socketEventTask?.cancel()
    }
    
    // MARK: - ARSessionDelegate
    
    func session(_ session: ARSession, didFailWithError error: Error) {
        // Present an error message to the user.
        guard error is ARError else { return }
        let errorWithInfo = error as NSError
        let messages = [
            errorWithInfo.localizedDescription,
            errorWithInfo.localizedFailureReason,
            errorWithInfo.localizedRecoverySuggestion
        ]
        let errorMessage = messages.compactMap({ $0 }).joined(separator: "\n")
        DispatchQueue.main.async {
            // Present an alert informing about the error that has occurred.
            let alertController = UIAlertController(title: "The AR session failed.", message: errorMessage, preferredStyle: .alert)
            let restartAction = UIAlertAction(title: "Restart Session", style: .default) { _ in
                alertController.dismiss(animated: true, completion: nil)
                self.session.run(self.configuration, options: .resetSceneReconstruction)
            }
            alertController.addAction(restartAction)
            self.present(alertController, animated: true, completion: nil)
        }
    }

    // Auto-hide the home indicator to maximize immersion in AR experiences.
    override var prefersHomeIndicatorAutoHidden: Bool {
        return true
    }
    
    // Hide the status bar to maximize immersion in AR experiences.
    override var prefersStatusBarHidden: Bool {
        return true
    }
}
