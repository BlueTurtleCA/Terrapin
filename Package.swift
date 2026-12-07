// swift-tools-version: 6.4
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

// The WinHTTP shim target exists only on Windows (macOS streams via
// URLSession.bytes(for:), Linux via the URLSession delegate path — neither is
// affected by the swift-corelibs-foundation upload stall the shim works
// around). The manifest is evaluated on the host building the package, so the
// host OS decides which graph we get.
#if os(Windows)
let helpersDependencies: [Target.Dependency] = ["Stores", "CTerrapinWinHTTP"]
// Swift does not allow `#if` inside a collection literal, so the Windows-only
// target is declared here and concatenated onto the `targets:` array below.
let winhttpTargets: [Target] = [
    .target(
        name: "CTerrapinWinHTTP",
        linkerSettings: [
            .linkedLibrary("winhttp")
        ]
    )
]
#else
let helpersDependencies: [Target.Dependency] = ["Stores"]
let winhttpTargets: [Target] = []
#endif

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
    dependencies: [],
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
            dependencies: helpersDependencies
        ),
        .target(
            name: "Tools",
            dependencies: [
                "Logger",
                "Stores",
                "Helpers"
            ]
        ),
        .target(
            name: "Agent",
            dependencies: [
                "Logger",
                "Stores",
                "Helpers",
                "Tools"
            ]
        ),
        .executableTarget(
            name: "CLI",
            dependencies: ["Logger", "Stores", "Tools", "Enums", "Helpers", "Agent"],
            resources: [
                .process("Resources/system_prompt_xcode.md"),
                .process("Resources/system_prompt_generic.md"),
                .process("Resources/system_prompt_androidstudio.md"),
                .process("Resources/system_prompt_snail.md"),
                .process("Resources/platform_instructions_mac.md"),
                .process("Resources/platform_instructions_windows.md"),
                .process("Resources/platform_instructions_linux.md"),
                .process("Resources/skills")
            ]
        ),
        .testTarget(
            name: "HelpersTests",
            dependencies: [
                "Helpers"
            ]
        ),
        .testTarget(
            name: "ToolsTests",
            dependencies: [
                "Tools"
            ]
        ),
        .testTarget(
            name: "AgentTests",
            dependencies: [
                "Agent",
                "Helpers"
            ]
        )
    ] + winhttpTargets // CTerrapinWinHTTP on Windows builds (declared above).
)
