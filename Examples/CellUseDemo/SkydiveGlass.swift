// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import Foundation
import MetalKit
import simd

// Compass contours match Scripts/render-public-art.cjs in a 1024-point square.
// Each profile gives the radius and depth of a section of the glass.
private enum GlassGeometry {
    typealias Point = SIMD2<Float>
    struct Vertex {
        let position: SIMD4<Float>
        let normal: SIMD4<Float>
    }
    static let outer: [Point] = [
        Point(424,132),
        Point(475,87),
        Point(549,87),
        Point(600,132),
        Point(892,424),
        Point(937,475),
        Point(937,549),
        Point(892,600),
        Point(600,892),
        Point(549,937),
        Point(475,937),
        Point(424,892),
        Point(132,600),
        Point(87,549),
        Point(87,475),
        Point(132,424),
        Point(424,132)
    ]
    static let outerSegments = "CLCLCLCL"
    static let kite: [Point] = [
        Point(709,311),
        Point(703,305),
        Point(692,305),
        Point(678,311),
        Point(320,465),
        Point(295,476),
        Point(295,499),
        Point(323,509),
        Point(454,556),
        Point(505,693),
        Point(515,720),
        Point(538,720),
        Point(549,695),
        Point(710,342),
        Point(716,328),
        Point(716,318),
        Point(709,311)
    ]
    static let kiteSegments = "CLCLLCLC"
    static func make() -> ([Vertex],[UInt32]) {
        var vertices = [Vertex]()
        var indices = [UInt32]()
        func shell(_ path:[Point], _ segments:String, profile:[Point], raised:Bool) {
            var contour = [Point]()
            var i = 0
            for op in segments {
                let a = path[i]
                let end = path[i+(op == "C" ? 3 : 1)]
                let steps = op == "C" ? 32 : 10
                if distance(a,end) > 0.1 {
                    for k in 0..<steps {
                        let f = Float(k)/Float(steps), g = 1-f
                        var point = a*g + end*f
                        if op == "C" {
                            let left = a*(g*g*g) + path[i+1]*(3*f*g*g)
                            let right = path[i+2]*(3*f*f*g) + end*(f*f*f)
                            point = left + right
                        }
                        contour.append((point - Point(512,512))/410)
                    }
                }
                i += op == "C" ? 3 : 1
            }
            let count = contour.count
            let offset = vertices.count
            let center = raised ? Point(0,0.01) : .zero
            func pos(_ row:Int,_ column:Int) -> SIMD3<Float> {
                let p = center + (contour[(column+count)%count]-center)*profile[row].x
                return SIMD3(p.x,p.y,profile[row].y)
            }
            for row in profile.indices {
                for j in contour.indices {
                    let here = pos(row,j)
                    let tangent = pos(row,j+1)-pos(row,j-1)
                    let slope = pos(min(row+1,profile.count-1),j)-pos(max(row-1,0),j)
                    let normal = profile[row].x == 0 ? SIMD3<Float>(0,0,row == 0 ? 1 : -1) : normalize(cross(slope,tangent)) * (raised ? -1 : 1)
                    vertices.append(Vertex(position:SIMD4(here,raised ? 1 : 0),normal:SIMD4(normal,profile[row].x)))
                    if row > 0 {
                        let a = UInt32(offset+(row-1)*count+j)
                        let b = UInt32(offset+(row-1)*count+(j+1)%count)
                        let c = a+UInt32(count), d = b+UInt32(count)
                        indices += [a,c,d,a,d,b]
                    }
                }
            }
        }
        shell(outer,outerSegments,profile:[
            Point(0,0.238),Point(0.32,0.23),Point(0.62,0.206),Point(0.76,0.183),
            Point(0.83,0.164),Point(0.88,0.144),Point(0.92,0.122),Point(0.95,0.099),
            Point(0.974,0.073),Point(0.99,0.043),Point(0.998,0.018),Point(1,0),
            Point(0.997,-0.053),Point(0.979,-0.098),Point(0.94,-0.132),Point(0.86,-0.154),
            Point(0.62,-0.19),Point(0.32,-0.21),Point(0,-0.22)
        ],raised:false)
        shell(kite,kiteSegments,profile:[
            Point(0,0.307),Point(0.6,0.301),Point(0.89,0.292),Point(0.95,0.285),
            Point(0.983,0.276),Point(1,0.262),Point(1,0.210)
        ],raised:true)
        return (vertices,indices)
    }
}

final class SkydiveGlass {
    nonisolated static func load(device: MTLDevice, image: CGImage, samples:Int) async throws -> sending SkydiveGlass {
        try SkydiveGlass(device:device,image:image,samples:samples)
    }
    private let pipeline: MTLRenderPipelineState
    private let depth: MTLDepthStencilState
    private let mesh, indices: MTLBuffer
    private let count: Int
    private let texture: MTLTexture
    let queue: MTLCommandQueue

    init(device: MTLDevice, image: CGImage, samples:Int) throws {
        let library = try device.makeLibrary(source:Self.shader,options:nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name:"rotateGlass")
        descriptor.fragmentFunction = library.makeFunction(name:"shadeGlass")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        descriptor.depthAttachmentPixelFormat = .depth32Float
        descriptor.rasterSampleCount = samples
        pipeline = try device.makeRenderPipelineState(descriptor:descriptor)
        let state = MTLDepthStencilDescriptor()
        state.isDepthWriteEnabled = true
        state.depthCompareFunction = .less
        let (v,i) = GlassGeometry.make()
        guard let q = device.makeCommandQueue(), let ds = device.makeDepthStencilState(descriptor:state),
              let vb = device.makeBuffer(bytes:v,length:v.count*MemoryLayout<GlassGeometry.Vertex>.stride),
              let ib = device.makeBuffer(bytes:i,length:i.count*MemoryLayout<UInt32>.stride)
        else { throw CocoaError(.coderInvalidValue) }
        queue = q; depth = ds; mesh = vb; indices = ib; count = i.count
        texture = try MTKTextureLoader(device:device).newTexture(cgImage:image,options:[.SRGB:false])
    }

    func draw(_ encoder: MTLRenderCommandEncoder, time:Float, listening:Float,
              orientation:simd_quatf, offset:SIMD2<Float>) {
        var settings = SIMD4(time,listening,offset.x,offset.y)
        var rotation = simd_float3x3(orientation)
        encoder.setRenderPipelineState(pipeline)
        encoder.setDepthStencilState(depth)
        encoder.setVertexBuffer(mesh,offset:0,index:0)
        encoder.setVertexBytes(&settings,length:MemoryLayout.size(ofValue:settings),index:1)
        encoder.setVertexBytes(&rotation,length:MemoryLayout.size(ofValue:rotation),index:2)
        encoder.setFragmentTexture(texture,index:0)
        encoder.setFragmentBytes(&settings,length:8,index:0)
        encoder.drawIndexedPrimitives(type:.triangle,indexCount:count,indexType:.uint32,indexBuffer:indices,indexBufferOffset:0)
        encoder.endEncoding()
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex { float4 point, normal; };
    struct Surface { float4 pos [[position]]; float3 n; float3 p; float2 uv; float raised; float radius; };
    vertex Surface rotateGlass(uint id [[vertex_id]], device const Vertex *mesh [[buffer(0)]],
                               constant float4 &params [[buffer(1)]],
                               constant float3x3 &gesture [[buffer(2)]]) {
        Vertex v = mesh[id];
        float t = params.x;
        float pitch = 0.20*sin(t*0.83+0.3);
        float yaw = 0.30*sin(t*0.67-0.28);
        float3x3 rx(float3(1,0,0),float3(0,cos(pitch),sin(pitch)),float3(0,-sin(pitch),cos(pitch)));
        float3x3 ry(float3(cos(yaw),0,-sin(yaw)),float3(0,1,0),float3(sin(yaw),0,cos(yaw)));
        float3x3 rotation = gesture*ry*rx;
        float3 p = rotation*v.point.xyz;
        float zoom = 0.899 + 0.014*sin(t*1.2) + params.y*(0.019+0.014*sin(t*3.1));
        float w = 1.0 - p.z*0.135;
        Surface s;
        s.pos = float4(p.x*zoom,-p.y*zoom+0.034*sin(t*1.2),0.5-0.4*p.z,w);
        // Keep the original 1.13x artwork scale inside the 1.2x canvas during a fling.
        s.pos.xy *= 1.13 / 1.2;
        s.pos.xy += float2(params.z,-params.w)*w;
        s.uv = v.point.xy*(410.0/1024.0) + 0.5;
        float3 normal = v.normal.xyz;
        if (v.point.w < 0.5) {
            float3 dome = normalize(float3(v.point.xy*0.33,v.point.z < 0 ? -1.0 : 1.0));
            normal = normalize(mix(dome,normal,smoothstep(0.64,0.985,v.normal.w)));
        }
        s.n = rotation*normal;
        s.p = p;
        s.raised = v.point.w;
        s.radius = v.normal.w;
        return s;
    }
    float softbox(float3 r,float3 dir,float2 size) {
        float3 u = normalize(cross(float3(0,1,0),dir));
        float3 v = cross(dir,u);
        float2 d = abs(float2(dot(r,u),dot(r,v))) / size;
        return smoothstep(0.25,0.7,dot(r,dir))*(1.0-smoothstep(0.54,1.18,length(d)));
    }
    fragment float4 shadeGlass(Surface s [[stage_in]],texture2d<float> art [[texture(0)]],
                               constant float2 &params [[buffer(0)]]) {
        constexpr sampler sampleArt(filter::linear,address::clamp_to_edge);
        float3 n = normalize(s.n);
        float3 eye = normalize(float3(0,0,7.4)-s.p);
        float3 r = reflect(-eye,n);
        float t = params.x;
        float edge = pow(1.0-saturate(dot(n,eye)),2.1);
        float3 key = normalize(float3(-0.62+0.35*sin(t*0.68),-0.86,0.72));
        float3 fill = normalize(float3(0.97,0.30*cos(t*0.69),0.39));
        float glint = softbox(r,key,float2(0.49,0.115));
        float ribbon = softbox(r,fill,float2(0.105,0.68));
        float diffuse = dot(n,key);
        float3 col = art.sample(sampleArt,s.uv).rgb;
        if (s.raised > 0.5) {
            col = mix(float3(0.015,0.24,0.40),float3(0.014,0.019,0.28),smoothstep(0.33,0.64,s.uv.y));
            col += float3(0.02,0.05,0.095)*diffuse;
            col *= 1.0-0.48*smoothstep(0.95,1.0,s.radius);
            col += float3(0.29,0.72,1.0)*(glint*0.83+ribbon*0.44+edge*0.32);
        } else {
            col *= 0.86+0.14*diffuse;
            col += float3(0.08,0.15,0.19)*pow(saturate(dot(r,key)),5.0);
            col += float3(0.29,0.58,0.8)*ribbon*0.63 + float3(0.88,0.99,1.0)*glint*0.50;
            col = mix(col,float3(0.12,0.41,0.85),edge*0.62);
            col += float3(0.27,0.73,1.0)*edge*0.28;
            col += float3(0.12,0.27,0.34)*pow(saturate(dot(r,normalize(float3(-0.1,0.91,-0.4)))),16.0);
        }
        return float4(saturate(col),1);
    }
    """
}
