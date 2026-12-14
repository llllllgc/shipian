import Foundation
import Vision
import ImageIO
import CoreGraphics

// All image buffers and Vision observations live for one preview only.
enum SmartAnalysis {
  static func analyze(_ path: String) throws -> [String: Any] {
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: 1024,
    ]
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    else { throw CocoaError(.fileReadCorruptFile) }
    let w = image.width, h = image.height
    guard w >= 16 && h >= 16 else { throw CocoaError(.fileReadCorruptFile) }
    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    let exif = properties?[kCGImagePropertyExifDictionary] as? [CFString: Any]
    let date = exif?[kCGImagePropertyExifDateTimeOriginal] as? String ?? ""
    let sub = exif?[kCGImagePropertyExifSubsecTimeOriginal] as? String ?? "0"
    var pixels = [UInt8](repeating: 0, count: w*h*4)
    try pixels.withUnsafeMutableBytes { bytes in
      guard let ctx = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                bytesPerRow: w*4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { throw CocoaError(.fileReadCorruptFile) }
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    var gray = [Int](repeating: 0, count: w*h)
    var grid = [Int](repeating: 0, count: 256*3)
    var counts = [Int](repeating: 0, count: 256)
    var low = 0, high = 0
    for y in 0..<h {
      for x in 0..<w {
        let i = y*w+x, j = i*4, cell = y*16/h*16+x*16/w
        let r = Int(pixels[j]), g = Int(pixels[j+1]), b = Int(pixels[j+2])
        gray[i] = (54*r+183*g+19*b+128) >> 8
        if gray[i] <= 3 { low += 1 }
        if gray[i] >= 252 { high += 1 }
        grid[cell*3] += r
        grid[cell*3+1] += g
        grid[cell*3+2] += b
        counts[cell] += 1
      }
    }
    let signature = Data(grid.indices.map { UInt8(grid[$0]/counts[$0/3]) })
    let bounds = CGRect(x: 1, y: 1, width: w-2, height: h-2)
    func focus(_ area: CGRect) -> Double {
      let rect = area.integral.intersection(bounds)
      guard !rect.isEmpty else { return 0 }
      var energy = 0.0
      for y in Int(rect.minY)..<Int(rect.maxY) {
        for x in Int(rect.minX)..<Int(rect.maxX) {
          let i = y*w+x
          let lap = 4*gray[i]-gray[i-1]-gray[i+1]-gray[i-w]-gray[i+w]
          energy += Double(min(lap*lap, 10000))
        }
      }
      return sqrt(energy / Double(rect.width*rect.height))
    }

    let landmarks = VNDetectFaceLandmarksRequest()
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    let detected = (try? handler.perform([landmarks])) != nil
    let faces = (landmarks.results ?? []).sorted { $0.boundingBox.width > $1.boundingBox.width }
    var sharp = focus(bounds)
    var output: [String: Any] = [
      "date": date, "sub": sub, "grid": signature, "ratio": Double(w)/Double(h),
      "low": Double(low)/Double(w*h), "high": Double(high)/Double(w*h),
      "faces": detected ? faces.count : -1,
    ]
    if let face = faces.first {
      let box = face.boundingBox
      output["cx"] = Double(box.midX)
      output["cy"] = Double(box.midY)
      output["width"] = Double(box.width)
      let rect = VNImageRectForNormalizedRect(box, w, h)
      let faceArea = CGRect(x: rect.minX, y: CGFloat(h)-rect.maxY, width: rect.width, height: rect.height)
      if rect.width >= 72 {
        let subject = faceArea.insetBy(dx: rect.width*0.12, dy: rect.height*0.12).integral.intersection(bounds)
        sharp = focus(subject)
        if !subject.isEmpty {
          var dark = 0, bright = 0
          for y in Int(subject.minY)..<Int(subject.maxY) {
            for x in Int(subject.minX)..<Int(subject.maxX) {
              let luma = gray[y*w+x]
              if luma <= 3 { dark += 1 }
              if luma >= 252 { bright += 1 }
            }
          }
          let area = Double(subject.width*subject.height)
          output["faceLow"] = Double(dark)/area
          output["faceHigh"] = Double(bright)/area
        }
      }
      if let pair = eyes(face, width: w, height: h) {
        output["opening"] = max(pair.left.opening, pair.right.opening)
        sharp = sharp*0.4 + (focus(pair.left.area)+focus(pair.right.area))*0.3
      }
    }

    // Keep exposure and focus on the original scale. Re-read only group
    // portraits with small faces at a higher resolution for eye contours.
    if faces.count > 1 {
      var people = faces
      var size = (w, h)
      if faces.contains(where: { $0.boundingBox.width * CGFloat(w) < 120 }) {
        var detailOptions = options
        detailOptions[kCGImageSourceThumbnailMaxPixelSize] = 2560
        if let detail = CGImageSourceCreateThumbnailAtIndex(source, 0, detailOptions as CFDictionary),
           detail.width > w {
          let request = VNDetectFaceLandmarksRequest()
          let detailHandler = VNImageRequestHandler(cgImage: detail, options: [:])
          if (try? detailHandler.perform([request])) != nil,
             let refined = request.results, refined.count >= faces.count {
            people = refined
            size = (detail.width, detail.height)
          }
        }
      }
      output["faces"] = people.count
      output["people"] = people.map { person -> [String: Double] in
        let box = person.boundingBox
        var values = ["x": Double(box.midX), "y": Double(1-box.midY),
                      "w": Double(box.width), "h": Double(box.height)]
        if let pair = eyes(person, width: size.0, height: size.1) {
          values["left"] = pair.left.opening
          values["right"] = pair.right.opening
        }
        return values
      }
    }
    output["sharp"] = sharp
    return output
  }

  private typealias Eye = (opening: Double, area: CGRect)
  private static func eyes(_ face: VNFaceObservation, width w: Int, height h: Int) -> (left: Eye, right: Eye)? {
    let rect = VNImageRectForNormalizedRect(face.boundingBox, w, h)
    guard face.confidence >= 0.6, rect.width >= 80,
          abs(face.yaw?.doubleValue ?? 1) < 0.45,
          abs(face.pitch?.doubleValue ?? 0) < 0.45 else { return nil }
    // Project eye points onto their longest axis to handle head roll.
    func eye(_ region: VNFaceLandmarkRegion2D?) -> Eye? {
      guard let region = region, region.pointCount >= 6 else { return nil }
      let points = region.pointsInImage(imageSize: CGSize(width: w, height: h))
      var span: CGFloat = 0
      var a = CGPoint.zero, b = CGPoint.zero
      for p in points {
        for q in points {
          let distance = hypot(q.x-p.x, q.y-p.y)
          if distance > span { span = distance; a = p; b = q }
        }
      }
      guard span >= 15 else { return nil }
      let heights = points.map { (($0.y-a.y)*(b.x-a.x)-($0.x-a.x)*(b.y-a.y))/span }
      let opening = (heights.max()! - heights.min()!)/span
      let area = CGRect(x: (a.x+b.x)/2-span*0.6, y: CGFloat(h)-(a.y+b.y)/2-span*0.35,
                        width: span*1.2, height: span*0.7)
      return (Double(opening), area)
    }
    guard let left = eye(face.landmarks?.leftEye), let right = eye(face.landmarks?.rightEye),
          left.opening.isFinite, right.opening.isFinite,
          left.opening < 0.7, right.opening < 0.7 else { return nil }
    return (left, right)
  }
}
