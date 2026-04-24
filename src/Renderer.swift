/*
The host app renderer.
*/

import Foundation
import Metal
import MetalKit
import ARKit
import simd

protocol RenderDestinationProvider {
    var currentRenderPassDescriptor: MTLRenderPassDescriptor? { get }
    var currentDrawable: CAMetalDrawable? { get }
    var colorPixelFormat: MTLPixelFormat { get set }
    var sampleCount: Int { get set }
}

// The max number of command buffers in flight.
let kMaxBuffersInFlight: Int = 3

// Vertex data for an image plane.
let kImagePlaneVertexData: [Float] = [
    -1.0, -1.0, 0.0, 1.0,
    1.0, -1.0, 1.0, 1.0,
    -1.0, 1.0, 0.0, 0.0,
    1.0, 1.0, 1.0, 0.0
]

class Renderer {
    struct ROIOverlayUniforms {
        var rectMin: SIMD2<Float>
        var rectMax: SIMD2<Float>
        var edgeThickness: Float
        var enabled: UInt32
    }

    let session: ARSession
    let device: MTLDevice
    let inFlightSemaphore = DispatchSemaphore(value: kMaxBuffersInFlight)
    var renderDestination: RenderDestinationProvider
    
    // Metal objects.
    var commandQueue: MTLCommandQueue!
    
    // An object that holds vertex information for source and destination rendering.
    var imagePlaneVertexBuffer: MTLBuffer!
    
    // An object that defines the Metal shaders that render the depth-colored image.
    var depthColorPipelineState: MTLRenderPipelineState!

    // A texture used to store depth information from the current frame.
    var depthTexture: CVMetalTexture?
    
    // A texture used to pass confidence information to the GPU for depth color rendering.
    var confidenceTexture: CVMetalTexture?
    
    // Captured image texture cache.
    var cameraImageTextureCache: CVMetalTextureCache!
    
    // The current viewport size.
    var viewportSize: CGSize = CGSize()

    // ROI settings used by the on-screen overlay guide.
    var gridWorldWidthMeters: Float = 2.0
    var gridWorldHeightMeters: Float = 4.0
    var overlayReferenceDepthMeters: Float = 2.5
    
    // Flag for viewport size changes.
    var viewportSizeDidChange: Bool = false
    
    // Initialize a renderer by setting up the AR session, GPU, and screen backing-store.
    init(session: ARSession, metalDevice device: MTLDevice, renderDestination: RenderDestinationProvider) {
        self.session = session
        self.device = device
        self.renderDestination = renderDestination
        
        // Perform one-time setup of the Metal objects.
        loadMetal()
    }
    
    // Schedule a draw to happen at a new size.
    func drawRectResized(size: CGSize) {
        viewportSize = size
        viewportSizeDidChange = true
    }
    
    func update() {
        // Wait to ensure only kMaxBuffersInFlight are getting proccessed by any stage in the Metal
        // pipeline (App, Metal, Drivers, GPU, etc).
        _ = inFlightSemaphore.wait(timeout: DispatchTime.distantFuture)
        
        // Create a new command buffer for each renderpass to the current drawable.
        if let commandBuffer = commandQueue.makeCommandBuffer() {
            commandBuffer.label = "MyCommand"
            
            // Add completion hander which signal _inFlightSemaphore when Metal and the GPU has fully
            // finished proccssing the commands we're encoding this frame.  This indicates when the
            // dynamic buffers, that we're writing to this frame, will no longer be needed by Metal
            // and the GPU.
            commandBuffer.addCompletedHandler { [weak self] commandBuffer in
                if let strongSelf = self {
                    strongSelf.inFlightSemaphore.signal()
                }
            }
            
            updateAppState()
            
            // Pass depth and confidence buffers to the GPU to render the depth color view.
            if let renderPassDescriptor = renderDestination.currentRenderPassDescriptor, let currentDrawable = renderDestination.currentDrawable {

                if let depthColorRenderEncoding = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) {
                    
                    // Set a label to identify this render pass in a captured Metal frame.
                    depthColorRenderEncoding.label = "MyDepthColorRenderEncoder"

                    // Schedule the depth-colored scene to be drawn to the screen.
                    doDepthColorRenderPass(renderEncoder: depthColorRenderEncoding)

                    // Finish encoding commands.
                    depthColorRenderEncoding.endEncoding()
                }
                
                // Schedule a present once the framebuffer is complete using the current drawable.
                commandBuffer.present(currentDrawable)
            }
            
            // Finalize rendering here & push the command buffer to the GPU.
            commandBuffer.commit()
        }
    }
    
    // MARK: - Private
    
    // Create and load our basic Metal state objects.
    func loadMetal() {
        // Set the default formats needed to render.
        renderDestination.colorPixelFormat = .bgra8Unorm
        renderDestination.sampleCount = 1
        
        // Create a vertex buffer with our image plane vertex data.
        let imagePlaneVertexDataCount = kImagePlaneVertexData.count * MemoryLayout<Float>.size
        imagePlaneVertexBuffer = device.makeBuffer(bytes: kImagePlaneVertexData, length: imagePlaneVertexDataCount, options: [])
        imagePlaneVertexBuffer.label = "ImagePlaneVertexBuffer"
        
        // Load all the shader files with a metal file extension in the project.
        let defaultLibrary = device.makeDefaultLibrary()!
                
        // Create a vertex descriptor for our image plane vertex buffer.
        let imagePlaneVertexDescriptor = MTLVertexDescriptor()
        
        // Positions.
        imagePlaneVertexDescriptor.attributes[0].format = .float2
        imagePlaneVertexDescriptor.attributes[0].offset = 0
        imagePlaneVertexDescriptor.attributes[0].bufferIndex = Int(kBufferIndexMeshPositions.rawValue)
        
        // Texture coordinates.
        imagePlaneVertexDescriptor.attributes[1].format = .float2
        imagePlaneVertexDescriptor.attributes[1].offset = 8
        imagePlaneVertexDescriptor.attributes[1].bufferIndex = Int(kBufferIndexMeshPositions.rawValue)
        
        // Buffer Layout.
        imagePlaneVertexDescriptor.layouts[0].stride = 16
        imagePlaneVertexDescriptor.layouts[0].stepRate = 1
        imagePlaneVertexDescriptor.layouts[0].stepFunction = .perVertex
                        
        // Create camera image texture cache.
        var textureCache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
        cameraImageTextureCache = textureCache
        
        // Define the shaders that will render the depth-colored image on the GPU.
        let depthColorVertexFunction = defaultLibrary.makeFunction(name: "depthColorVertexTransform")!
        let depthColorFragmentFunction = defaultLibrary.makeFunction(name: "depthColorFragmentShader")!
        let depthColorPipelineStateDescriptor = MTLRenderPipelineDescriptor()
        depthColorPipelineStateDescriptor.label = "DepthColorPipeline"
        depthColorPipelineStateDescriptor.rasterSampleCount = renderDestination.sampleCount
        depthColorPipelineStateDescriptor.vertexFunction = depthColorVertexFunction
        depthColorPipelineStateDescriptor.fragmentFunction = depthColorFragmentFunction
        depthColorPipelineStateDescriptor.vertexDescriptor = imagePlaneVertexDescriptor
        depthColorPipelineStateDescriptor.colorAttachments[0].pixelFormat = renderDestination.colorPixelFormat

        // Initialize the pipeline.
        do {
            try depthColorPipelineState = device.makeRenderPipelineState(descriptor: depthColorPipelineStateDescriptor)
        } catch let error {
            print("Failed to create depth color pipeline state, error \(error)")
        }
        
        // Create the command queue for one frame of rendering work.
        commandQueue = device.makeCommandQueue()
    }
    
    // Updates any app state.
    func updateAppState() {

        // Get the AR session's current frame.
        guard let currentFrame = session.currentFrame else {
            return
        }
        
        // Prepare the current frame's depth and confidence images for transfer to the GPU.
        updateARDepthTexures(frame: currentFrame)
        
        // Update the destination-rendering vertex info if the size of the screen changed.
        if viewportSizeDidChange {
            viewportSizeDidChange = false
            updateImagePlane(frame: currentFrame)
        }
    }
        
    // Assigns an appropriate MTL pixel format given the argument pixel-buffer's format.
    fileprivate func setMTLPixelFormat(_ texturePixelFormat: inout MTLPixelFormat?, basedOn pixelBuffer: CVPixelBuffer!) {
        if CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_DepthFloat32 {
            texturePixelFormat = .r32Float
        } else if CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_OneComponent8 {
            texturePixelFormat = .r8Uint
        } else {
            fatalError("Unsupported ARDepthData pixel-buffer format.")
        }
    }

    // Prepares the scene depth information for transfer to the GPU for rendering.
    func updateARDepthTexures(frame: ARFrame) {
        // Get the scene depth or smoothed scene depth from the current frame.
        guard let sceneDepth = frame.smoothedSceneDepth ?? frame.sceneDepth else {
            print("Failed to acquire scene depth.")
            return
        }
        var pixelBuffer: CVPixelBuffer!
        pixelBuffer = sceneDepth.depthMap
        
        // Set up the destination pixel format for the depth information, and
        // create a Metal texture from the depth image provided by ARKit.
        var texturePixelFormat: MTLPixelFormat!
        setMTLPixelFormat(&texturePixelFormat, basedOn: pixelBuffer)
        depthTexture = createTexture(fromPixelBuffer: pixelBuffer, pixelFormat: texturePixelFormat, planeIndex: 0)

        // Get the current depth confidence values from the current frame.
        // Set up the destination pixel format for the confidence information, and
        // create a Metal texture from the confidence image provided by ARKit.
        pixelBuffer = sceneDepth.confidenceMap
        setMTLPixelFormat(&texturePixelFormat, basedOn: pixelBuffer)
        confidenceTexture = createTexture(fromPixelBuffer: pixelBuffer, pixelFormat: texturePixelFormat, planeIndex: 0)
    }
        
    // Creates a Metal texture with the argument pixel format from a CVPixelBuffer at the argument plane index.
    func createTexture(fromPixelBuffer pixelBuffer: CVPixelBuffer, pixelFormat: MTLPixelFormat, planeIndex: Int) -> CVMetalTexture? {
        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, planeIndex)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, planeIndex)
        
        var texture: CVMetalTexture? = nil
        let status = CVMetalTextureCacheCreateTextureFromImage(nil, cameraImageTextureCache, pixelBuffer, nil, pixelFormat,
                                                               width, height, planeIndex, &texture)
        
        if status != kCVReturnSuccess {
            texture = nil
        }
        
        return texture
    }
    
    // Sets up vertex data (source and destination rectangles) rendering.
    func updateImagePlane(frame: ARFrame) {
        // Update the texture coordinates of the image plane to aspect fill the viewport.
        let displayToCameraTransform = frame.displayTransform(for: .landscapeRight, viewportSize: viewportSize).inverted()
        let vertexData = imagePlaneVertexBuffer.contents().assumingMemoryBound(to: Float.self)
        for index in 0...3 {
            let textureCoordIndex = 4 * index + 2
            let textureCoord = CGPoint(x: CGFloat(kImagePlaneVertexData[textureCoordIndex]), y: CGFloat(kImagePlaneVertexData[textureCoordIndex + 1]))
            let transformedCoord = textureCoord.applying(displayToCameraTransform)
            vertexData[textureCoordIndex] = Float(transformedCoord.x)
            vertexData[textureCoordIndex + 1] = Float(transformedCoord.y)
        }
    }

    // Schedules the depth-colored image to be rendered on the GPU.
    func doDepthColorRenderPass(renderEncoder: MTLRenderCommandEncoder) {
        guard let confidenceTexture = confidenceTexture,
              let depthTexture = depthTexture,
              let currentFrame = session.currentFrame,
              let depthTextureMTL = CVMetalTextureGetTexture(depthTexture),
              let confidenceTextureMTL = CVMetalTextureGetTexture(confidenceTexture) else {
            return
        }

        renderEncoder.pushDebugGroup("DepthColorPass")
        renderEncoder.setCullMode(.none)
        renderEncoder.setRenderPipelineState(depthColorPipelineState)

        renderEncoder.setVertexBuffer(imagePlaneVertexBuffer, offset: 0, index: 0)
        renderEncoder.setVertexBuffer(imagePlaneVertexBuffer, offset: 0, index: 1)

        renderEncoder.setFragmentTexture(depthTextureMTL, index: 0)
        renderEncoder.setFragmentTexture(confidenceTextureMTL, index: 1)

        var overlayUniforms = makeROIOverlayUniforms(frame: currentFrame)
        renderEncoder.setFragmentBytes(&overlayUniforms,
                                       length: MemoryLayout<ROIOverlayUniforms>.stride,
                                       index: 0)

        renderEncoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        renderEncoder.popDebugGroup()
    }
    
    private func makeROIOverlayUniforms(frame: ARFrame) -> ROIOverlayUniforms {
        guard let depthTexture = depthTexture,
              let depthTextureMTL = CVMetalTextureGetTexture(depthTexture) else {
            return ROIOverlayUniforms(rectMin: SIMD2<Float>(0, 0),
                                      rectMax: SIMD2<Float>(1, 1),
                                      edgeThickness: 0.0025,
                                      enabled: 0)
        }

        let depthWidth = Float(depthTextureMTL.width)
        let depthHeight = Float(depthTextureMTL.height)
        guard depthWidth > 0, depthHeight > 0 else {
            return ROIOverlayUniforms(rectMin: SIMD2<Float>(0, 0),
                                      rectMax: SIMD2<Float>(1, 1),
                                      edgeThickness: 0.0025,
                                      enabled: 0)
        }

        let intrinsics = frame.camera.intrinsics
        let imageResolution = frame.camera.imageResolution
        let scaleX = depthWidth / Float(imageResolution.width)
        let scaleY = depthHeight / Float(imageResolution.height)

        let fx = intrinsics.columns.0.x * scaleX
        let fy = intrinsics.columns.1.y * scaleY
        let cx = intrinsics.columns.2.x * scaleX
        let cy = intrinsics.columns.2.y * scaleY

        let halfWidth = max(gridWorldWidthMeters, 0.01) * 0.5
        let halfHeight = max(gridWorldHeightMeters, 0.01) * 0.5
        let referenceDepth = max(overlayReferenceDepthMeters, 0.1)

        let uHalf = fx > 0 ? (fx * halfWidth / referenceDepth) / depthWidth : 0
        let vHalf = fy > 0 ? (fy * halfHeight / referenceDepth) / depthHeight : 0
        let uCenter = cx / depthWidth
        let vCenter = cy / depthHeight

        // Restrict the overlay to the camera UV region currently visible on screen after aspect-fill crop.
        let displayToCameraTransform = frame.displayTransform(for: .landscapeRight, viewportSize: viewportSize).inverted()
        let visibleCorners = [
            CGPoint(x: 0, y: 0).applying(displayToCameraTransform),
            CGPoint(x: 1, y: 0).applying(displayToCameraTransform),
            CGPoint(x: 0, y: 1).applying(displayToCameraTransform),
            CGPoint(x: 1, y: 1).applying(displayToCameraTransform)
        ]
        let visibleMinX = visibleCorners.map { Float($0.x) }.min() ?? 0
        let visibleMaxX = visibleCorners.map { Float($0.x) }.max() ?? 1
        let visibleMinY = visibleCorners.map { Float($0.y) }.min() ?? 0
        let visibleMaxY = visibleCorners.map { Float($0.y) }.max() ?? 1

        let minX = min(max(uCenter - uHalf, visibleMinX), visibleMaxX)
        let maxX = min(max(uCenter + uHalf, visibleMinX), visibleMaxX)
        let minY = min(max(vCenter - vHalf, visibleMinY), visibleMaxY)
        let maxY = min(max(vCenter + vHalf, visibleMinY), visibleMaxY)

        if maxX - minX < 0.0001 || maxY - minY < 0.0001 {
            return ROIOverlayUniforms(rectMin: SIMD2<Float>(0, 0),
                                      rectMax: SIMD2<Float>(1, 1),
                                      edgeThickness: 0.0025,
                                      enabled: 0)
        }

        return ROIOverlayUniforms(rectMin: SIMD2<Float>(minX, minY),
                                  rectMax: SIMD2<Float>(maxX, maxY),
                                  edgeThickness: 0.003,
                                  enabled: 1)
    }

}
