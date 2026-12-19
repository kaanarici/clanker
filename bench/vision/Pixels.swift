import Foundation
import CoreGraphics
import CoreVideo

func frame(_ width: Int, _ height: Int, _ change: Int, _ seed: Int) -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    precondition(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer) == 0)
    let pb = buffer!
    precondition(CVPixelBufferLockBaseAddress(pb, []) == 0)
    defer { CVPixelBufferUnlockBaseAddress(pb, []) }
    let stride = CVPixelBufferGetBytesPerRow(pb)
    let start = CVPixelBufferGetBaseAddress(pb)!
    func fill(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ color: UInt32) {
        for r in y..<min(y+h, height) {
            let ptr = start.advanced(by: r*stride).assumingMemoryBound(to: UInt32.self)
            for i in x..<min(x+w, width) { ptr[i] = color | 0xff000000 }
        }
    }
    fill(0,0,width,height,0xf5f5f5)
    fill(0,0,width,38,0x363849)
    fill(0,38,184,height-38,0xd4d7db)
    var rng = UInt64(seed)
    func next() -> Int {
        rng = rng &* 6364136223846793005 &+ 1
        return Int(rng >> 32)
    }
    for y in Swift.stride(from: 56, to: height-34, by: 36) {
        fill(16,y,85+next()%61,10,0x636774)
        fill(194,y+24,width-210,1,0x9d9fa3)
        for x in Swift.stride(from: 215, to: width-80, by: 135) {
            for j in 0..<(3+next()%11) {
                fill(x+j*7, y+next()%3, 2+next()%4, 6+next()%7, 0x28313b)
            }
        }
    }
    let x = width/2+seed%73, y = height/2+seed%23
    switch change {
    case 1: fill(x,y,1,1,0)
    case 2: fill(x,y,2,18,0)
    case 3: fill(x,y,3,14,0); fill(x,y,10,3,0); fill(x,y+6,9,3,0)
    case 4: fill(x,y,43,19,0x2678e0)
    case 5: fill(x,y,12,12,0x0)
    case 6: fill(1,1,18,18,0xffffff)
    default: break
    }
    return pb
}
let region = CGRect(x: 0.07, y: 0.05, width: 0.85, height: 0.89)
func ticks() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
