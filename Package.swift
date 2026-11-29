// swift-tools-version: 6.4
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "Terrapin",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(
            name: "terrapin",
            targets: ["CLI"]
        )
    ],
    dependencies: [
        .package(
            url: "https://github.com/swift-server/async-http-client.git",
            from: "1.37.0"
        ),
        .package(
            url: "https://github.com/apple/swift-nio.git",
            from: "2.100.0"
        )
    ],
    targets: [
        .target(
            name: "Logger"
        ),
        .target(
            name: "Stores",
            dependencies: ["Logger"]
        ),
        .target(
            name: "Enums"
        ),
        .target(
            name: "Helpers",
            dependencies: [
                "Stores",
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOFoundationEssentialsCompat", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio")
            ]
        ),
        .target(
            name: "Tools",
            dependencies: [
                "Logger",
                "Stores",
                "Helpers",
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOFoundationEssentialsCompat", package: "swift-nio")
            ]
        ),
        .target(
            name: "Agent",
            dependencies: [
                "Logger",
                "Stores",
                "Helpers",
                "Tools",
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOFoundationEssentialsCompat", package: "swift-nio")
            ]
        ),
        .executableTarget(
            name: "CLI",
            dependencies: ["Logger", "Stores", "Tools", "Enums", "Helpers", "Agent"],
            resources: [
                .process("Resources/system_prompt_xcode.md"),
                .process("Resources/system_prompt_generic.md"),
                .process("Resources/system_prompt_androidstudio.md"),
                .process("Resources/platform_instructions_mac.md"),
                .process("Resources/platform_instructions_windows.md"),
                .process("Resources/platform_instructions_linux.md"),
                .process("Resources/skills")
            ]
        ),
        .testTarget(
            name: "HelpersTests",
            dependencies: [
                "Helpers",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "AsyncHTTPClient", package: "async-http-client")
            ]
        ),
        .testTarget(
            name: "ToolsTests",
            dependencies: [
                "Tools",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "AsyncHTTPClient", package: "async-http-client")
            ]
        ),
        .testTarget(
            name: "AgentTests",
            dependencies: [
                "Agent",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "AsyncHTTPClient", package: "async-http-client")
            ]
        )
    ]
)
