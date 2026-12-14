// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ZSpeakFluidAudio",
    platforms: [.iOS(.v17)],
    products: [
        .library(
            name: "ZSpeakFluidAudio",
            targets: ["ZSpeakFluidAudio"]
        )
    ],
    dependencies: [
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git",
            exact: "0.18.3",
            traits: []
        )
    ],
    targets: [
        .target(
            name: "ZSpeakFluidAudio",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio")
            ]
        )
    ]
)
