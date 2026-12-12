import AppKit

let size = CGFloat(180)
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
let context = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8,
                        bytesPerRow: 0, space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
let start = CGColor(red: 0.055, green: 0.12, blue: 0.21, alpha: 1)
let end = CGColor(red: 0.026, green: 0.048, blue: 0.09, alpha: 1)
let gradient = CGGradient(colorsSpace: colorSpace, colors: [start, end] as CFArray, locations: [0, 1])!
context.drawLinearGradient(gradient, start: CGPoint(x: 30, y: size), end: CGPoint(x: 160, y: 0), options: [])
let accent = CGColor(red: 0.40, green: 0.88, blue: 0.96, alpha: 1)
context.setStrokeColor(accent)
context.setLineWidth(6)
context.setLineCap(.round)
context.addPath(CGPath(roundedRect: CGRect(x: 33, y: 55, width: 114, height: 78),
                       cornerWidth: 12, cornerHeight: 12, transform: nil))
context.move(to: CGPoint(x: 90, y: 55))
context.addLine(to: CGPoint(x: 90, y: 39))
context.move(to: CGPoint(x: 67, y: 39))
context.addLine(to: CGPoint(x: 113, y: 39))
context.strokePath()
context.setFillColor(accent)
context.move(to: CGPoint(x: 78, y: 114))
context.addLine(to: CGPoint(x: 112, y: 89))
context.addLine(to: CGPoint(x: 98, y: 87))
context.addLine(to: CGPoint(x: 104, y: 76))
context.addLine(to: CGPoint(x: 97, y: 73))
context.addLine(to: CGPoint(x: 91, y: 85))
context.addLine(to: CGPoint(x: 80, y: 77))
context.closePath()
context.fillPath()
let bitmap = NSBitmapImageRep(cgImage: context.makeImage()!)
try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
