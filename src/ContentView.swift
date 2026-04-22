/*
SwiftUI root view for hosting the AR experience and overlay controls.
*/

import SwiftUI
import ARKit

struct ContentView: View {
    @State private var streamingStatus = "Not configured"
    @State private var cameraPoseText = "x: --\ny: --\nθ: --"

    private var supportsSceneDepth: Bool {
        ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) &&
        ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth)
    }

    var body: some View {
        Group {
            if supportsSceneDepth {
                HStack(spacing: 0) {
                    SceneDepthView(
                        onCameraPoseUpdate: { pose in
                            cameraPoseText = String(
                                format: "x: %.3f\ny: %.3f\nθ: %.1f°",
                                pose.x,
                                pose.y,
                                pose.theta * 180 / .pi
                            )
                        },
                        onStreamingStatusUpdate: { status in
                            streamingStatus = status
                        }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()

                    Divider()

                    VStack(alignment: .leading, spacing: 16) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Camera Pose")
                                .font(.headline)
                            Text(cameraPoseText)
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("Streaming")
                                .font(.headline)

                            if streamingStatus == "Connecting" {
                                HStack(spacing: 10) {
                                    ProgressView()
                                        .progressViewStyle(.circular)
                                    Text(streamingStatus)
                                        .font(.system(.body, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            } else {
                                Text(streamingStatus)
                                    .font(.system(.body, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxHeight: .infinity, alignment: .topLeading)
                    .padding(16)
                    .background(.ultraThinMaterial)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                UnsupportedDeviceView()
            }
        }
    }
}

private struct SceneDepthView: UIViewControllerRepresentable {
    var onCameraPoseUpdate: (CameraPose2D) -> Void = { _ in }
    var onStreamingStatusUpdate: (String) -> Void = { _ in }

    func makeUIViewController(context: Context) -> ViewController {
        let viewController = ViewController()
        viewController.onCameraPoseUpdate = onCameraPoseUpdate
        viewController.onStreamingStatusUpdate = onStreamingStatusUpdate
        return viewController
    }

    func updateUIViewController(_ uiViewController: ViewController, context: Context) {
        uiViewController.onCameraPoseUpdate = onCameraPoseUpdate
        uiViewController.onStreamingStatusUpdate = onStreamingStatusUpdate
    }
}

private struct UnsupportedDeviceView: View {
    var body: some View {
        VStack(spacing: 12) {
            Text("Unsupported Device")
                .font(.largeTitle)
                .fontWeight(.semibold)

            Text("This sample app requires a LiDAR-capable device, such as the second-generation iPad Pro 11-inch and fourth-generation iPad Pro 12.9-inch.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground))
    }
}
