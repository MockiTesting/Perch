#!/usr/bin/env swift
// make_icon_rect.swift
// 以原图 perch2b_v2.png 为唯一素材，用标准 macOS 圆角矩形遮罩裁出干净的 squircle 图标。
// 关键修正（对比之前的失败）：
//   1. 用标准 rounded-rect (rx=185/824≈22.4%)，不是 superellipse(n=5)
//   2. 用 sips 高质量缩放，不用 CILanczos（避免 alpha 振铃断裂）
//   3. 边缘高光描边保留（它是原图玻璃质感的一部分，不再做高光抑制——那会损伤原图细节）

import AppKit
import CoreGraphics

let args = CommandLine.arguments
guard args.count >= 3 else {
    print("用法: make_icon_rect.swift <源图> <输出目录>")
    exit(1)
}
let srcPath = args[1]
let outDir = args[2]

// 原图 1024×1024，squircle 底板边界 x[100,924] y[100,924]（实测）
// 圆角半径：macOS Big Sur 标准 ≈ 185/824 ≈ 0.2245（相对 824 边长）
let S = 1024          // 输出主图尺寸
let plateX: CGFloat = 100
let plateY: CGFloat = 100
let plateW: CGFloat = 824
let plateH: CGFloat = 824
let cornerR: CGFloat = 185   // 标准圆角半径

// 载入源图
guard let srcImg = NSImage(contentsOfFile: srcPath) else {
    print("无法载入源图: \(srcPath)"); exit(1)
}
guard let srcCG = srcImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    print("无法获取 CGImage"); exit(1)
}

// 创建输出目录
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
let iconDir = outDir + "/AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: iconDir, withIntermediateDirectories: true)

// 1. 生成 1024 主图：用圆角矩形遮罩
func makeMaskedImage(size: Int) -> CGImage? {
    guard let ctx = CGContext(data: nil, width: size, height: size,
                              bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    // 透明背景
    ctx.clear(CGRect(x: 0, y: 0, width: size, height: size))
    // 圆角矩形遮罩
    let path = CGPath(roundedRect: CGRect(x: plateX, y: plateY, width: plateW, height: plateH),
                      cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)
    ctx.addPath(path)
    ctx.clip()
    // 绘制源图（原图 1024 → 输出 1024，1:1）
    ctx.draw(srcCG, in: CGRect(x: 0, y: 0, width: size, height: size))
    return ctx.makeImage()
}

func writePNG(_ cg: CGImage, to path: String) {
    let rep = NSBitmapImageRep(cgImage: cg)
    if let data = rep.representation(using: .png, properties: [:]) {
        try? data.write(to: URL(fileURLWithPath: path))
    }
}

// 生成 1024 主图
guard let main = makeMaskedImage(size: S) else { print("生成主图失败"); exit(1) }
writePNG(main, to: outDir + "/AppIcon.png")

// 2. 用 sips 从 1024 主图生成 10 档尺寸（sips 的高质量缩放避免 alpha 断裂）
let mainPng = outDir + "/AppIcon.png"
let specs: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png"),
]
for (px, name) in specs {
    let out = iconDir + "/" + name
    let task = Process()
    task.launchPath = "/usr/bin/sips"
    task.arguments = ["-z", String(px), String(px), mainPng, "--out", out]
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    task.launch()
    task.waitUntilExit()
}

// 3. 打包 icns
let icnsTask = Process()
icnsTask.launchPath = "/usr/bin/iconutil"
icnsTask.arguments = ["-c", "icns", iconDir, "-o", outDir + "/AppIcon.icns"]
icnsTask.standardOutput = FileHandle.nullDevice
icnsTask.standardError = FileHandle.nullDevice
icnsTask.launch()
icnsTask.waitUntilExit()

print("完成: \(outDir)/AppIcon.png + AppIcon.icns")
