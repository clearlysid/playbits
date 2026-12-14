#!/usr/bin/env python3
"""Generates Playbits/Playbits.xcodeproj for iOS/iPadOS deployment."""
import hashlib
import os
from pathlib import Path

PLAYBITS_ROOT = Path(__file__).resolve().parent.parent
PROJ_DIR = PLAYBITS_ROOT / "Playbits.xcodeproj"
PROJ_DIR.mkdir(parents=True, exist_ok=True)
DEV_TEAM = os.environ.get("PLAYBITS_DEV_TEAM", "")
BUNDLE_ID = os.environ.get("PLAYBITS_BUNDLE_ID", "play.bits.dev")


def uid(seed: str) -> str:
    return hashlib.sha1(seed.encode("utf-8")).hexdigest()[:24].upper()


# Collect all Swift source files
swift_files = sorted(
    str(p.relative_to(PLAYBITS_ROOT))
    for p in (PLAYBITS_ROOT / "Sources" / "Playbits").rglob("*.swift")
)
c_files = ["Sources/CChiaki/cchiaki_bridge.c"]
resource_files = [
    "Sources/Playbits/Resources/backdrop.jpg",
    "Sources/Playbits/Resources/playbit_logo.png",
    "iOS/Assets.xcassets",
]

webrtc_fw = ".build/artifacts/webrtc/WebRTC/WebRTC.xcframework/ios-arm64/WebRTC.framework"

# Build file & file reference tables
pbx_file_refs = []
pbx_build_files = []
sources_build_ids = []
resources_build_ids = []
frameworks_build_ids = []
embed_build_ids = []
group_children = []


def add_file_ref(path: str, file_type: str, source_tree: str = '"<group>"'):
    ref_id = uid(f"ref:{path}")
    name = os.path.basename(path)
    pbx_file_refs.append(
        f'\t\t{ref_id} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = {file_type}; name = "{name}"; path = "{path}"; sourceTree = {source_tree}; }};'
    )
    group_children.append(f"\t\t\t\t{ref_id} /* {name} */,")
    return ref_id


for f in swift_files:
    ref = add_file_ref(f, "sourcecode.swift")
    bf = uid(f"bf:src:{f}")
    pbx_build_files.append(f"\t\t{bf} /* {os.path.basename(f)} in Sources */ = {{isa = PBXBuildFile; fileRef = {ref}; }};")
    sources_build_ids.append(f"\t\t\t\t{bf},")

for f in c_files:
    ref = add_file_ref(f, "sourcecode.c.c")
    bf = uid(f"bf:src:{f}")
    pbx_build_files.append(f"\t\t{bf} /* {os.path.basename(f)} in Sources */ = {{isa = PBXBuildFile; fileRef = {ref}; }};")
    sources_build_ids.append(f"\t\t\t\t{bf},")

for f in resource_files:
    ft = "folder.assetcatalog" if f.endswith(".xcassets") else "file"
    ref = add_file_ref(f, ft)
    bf = uid(f"bf:res:{f}")
    pbx_build_files.append(f"\t\t{bf} /* {os.path.basename(f)} in Resources */ = {{isa = PBXBuildFile; fileRef = {ref}; }};")
    resources_build_ids.append(f"\t\t\t\t{bf},")

# WebRTC.framework (link + embed)
webrtc_ref = add_file_ref(webrtc_fw, "wrapper.framework")
webrtc_link_bf = uid("bf:fw:webrtc")
webrtc_embed_bf = uid("bf:embed:webrtc")
pbx_build_files.append(f"\t\t{webrtc_link_bf} /* WebRTC.framework in Frameworks */ = {{isa = PBXBuildFile; fileRef = {webrtc_ref}; }};")
pbx_build_files.append(
    f"\t\t{webrtc_embed_bf} /* WebRTC.framework in Embed Frameworks */ = {{isa = PBXBuildFile; fileRef = {webrtc_ref}; settings = {{ATTRIBUTES = (CodeSignOnCopy, RemoveHeadersOnCopy, ); }}; }};"
)
frameworks_build_ids.append(f"\t\t\t\t{webrtc_link_bf},")
embed_build_ids.append(f"\t\t\t\t{webrtc_embed_bf},")

# Product reference
product_ref = uid("product:Playbits.app")
pbx_file_refs.append(
    f'\t\t{product_ref} /* Playbits.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = Playbits.app; sourceTree = BUILT_PRODUCTS_DIR; }};'
)

# IDs
project_id = uid("project")
main_group_id = uid("group:main")
products_group_id = uid("group:products")
target_id = uid("target:Playbits")
sources_phase_id = uid("phase:sources")
frameworks_phase_id = uid("phase:frameworks")
resources_phase_id = uid("phase:resources")
embed_phase_id = uid("phase:embed")
seed_phase_id = uid("phase:seed")
proj_cfg_list_id = uid("cfglist:project")
target_cfg_list_id = uid("cfglist:target")
proj_debug_id = uid("cfg:project:debug")
proj_release_id = uid("cfg:project:release")
target_debug_id = uid("cfg:target:debug")
target_release_id = uid("cfg:target:release")

header_search_paths = [
    "$(inherited)",
    "$(PROJECT_DIR)/Sources/CChiaki/include",
    "$(PROJECT_DIR)/ThirdParty/chiaki-ng/lib/include",
    "$(PROJECT_DIR)/ThirdParty/chiaki-ng/build-ios/lib/include",
    "$(PROJECT_DIR)/ThirdParty/chiaki-ng/build-ios/lib/protobuf",
    "$(PROJECT_DIR)/ThirdParty/chiaki-ng/third-party/nanopb",
    "$(PROJECT_DIR)/ThirdParty/ios-deps/install/include",
]

other_ldflags = [
    "$(inherited)",
    "$(PROJECT_DIR)/ThirdParty/chiaki-ng/build-ios/lib/libchiaki.a",
    "$(PROJECT_DIR)/ThirdParty/chiaki-ng/build-ios/third-party/curl/lib/libcurl.a",
    "$(PROJECT_DIR)/ThirdParty/chiaki-ng/build-ios/third-party/libjerasure.a",
    "$(PROJECT_DIR)/ThirdParty/chiaki-ng/build-ios/third-party/libgf_complete.a",
    "$(PROJECT_DIR)/ThirdParty/chiaki-ng/build-ios/_deps/json-c-build/libjson-c.a",
    "$(PROJECT_DIR)/ThirdParty/chiaki-ng/build-ios/_deps/miniupnpc-build/libminiupnpc.a",
    "$(PROJECT_DIR)/ThirdParty/ios-deps/install/lib/libssl.a",
    "$(PROJECT_DIR)/ThirdParty/ios-deps/install/lib/libcrypto.a",
    "$(PROJECT_DIR)/ThirdParty/ios-deps/install/lib/libopus.a",
    "$(PROJECT_DIR)/ThirdParty/ios-deps/install/lib/libevent.a",
    "$(PROJECT_DIR)/ThirdParty/ios-deps/install/lib/libevent_pthreads.a",
    "-lz",
    "-framework", "Metal",
    "-framework", "MetalKit",
    "-framework", "MetalFX",
    "-framework", "VideoToolbox",
    "-framework", "AVFoundation",
    "-framework", "AudioToolbox",
    "-framework", "CoreMedia",
    "-framework", "CoreVideo",
    "-framework", "GameController",
    "-framework", "CoreHaptics",
    "-framework", "WebKit",
    "-framework", "Security",
    "-framework", "SystemConfiguration",
]

def fmt_list(items):
    return "(\n" + "".join(f'\t\t\t\t\t"{i}",\n' for i in items) + "\t\t\t\t)"

common_target_settings = f"""\t\t\t\tASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;
\t\t\t\tCODE_SIGN_STYLE = Automatic;
\t\t\t\tCURRENT_PROJECT_VERSION = 1;
\t\t\t\tDEVELOPMENT_TEAM = "{DEV_TEAM}";
\t\t\t\tENABLE_BITCODE = NO;
\t\t\t\tENABLE_DEBUG_DYLIB = NO;
\t\t\t\tENABLE_PREVIEWS = NO;
\t\t\t\tFRAMEWORK_SEARCH_PATHS = (
\t\t\t\t\t"$(inherited)",
\t\t\t\t\t"$(PROJECT_DIR)/.build/artifacts/webrtc/WebRTC/WebRTC.xcframework/ios-arm64",
\t\t\t\t);
\t\t\t\tGENERATE_INFOPLIST_FILE = NO;
\t\t\t\tHEADER_SEARCH_PATHS = {fmt_list(header_search_paths)};
\t\t\t\tINFOPLIST_FILE = iOS/Info.plist;
\t\t\t\tIPHONEOS_DEPLOYMENT_TARGET = 18.0;
\t\t\t\tLD_RUNPATH_SEARCH_PATHS = (
\t\t\t\t\t"$(inherited)",
\t\t\t\t\t"@executable_path/Frameworks",
\t\t\t\t);
\t\t\t\tMARKETING_VERSION = 1.0;
\t\t\t\tOTHER_LDFLAGS = {fmt_list(other_ldflags)};
\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = {BUNDLE_ID};
\t\t\t\tPRODUCT_NAME = Playbits;
\t\t\t\tSDKROOT = iphoneos;
\t\t\t\tSUPPORTED_PLATFORMS = iphoneos;
\t\t\t\tSWIFT_INCLUDE_PATHS = (
\t\t\t\t\t"$(inherited)",
\t\t\t\t\t"$(PROJECT_DIR)/Sources/CChiaki",
\t\t\t\t);
\t\t\t\tSWIFT_VERSION = 5.0;
\t\t\t\tTARGETED_DEVICE_FAMILY = "1,2";"""

seed_script = (
    'cp \\"${PROJECT_DIR}/Sources/Playbits/Rendering/MetalVideoShaders.metal\\" \\"${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/MetalVideoShaders.metal\\"\\n'
    'if [ \\"${PLAYBITS_SEED_DATA:-0}\\" = \\"1\\" ]; then\\n'
    '  SEED_SRC=\\"$HOME/Library/Application Support/Playbits\\"\\n'
    '  SEED_DST=\\"${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/SeedData\\"\\n'
    '  mkdir -p \\"$SEED_DST\\"\\n'
    '  for f in xbox_auth.json psn_auth.json playstation.json; do\\n'
    '    if [ -f \\"$SEED_SRC/$f\\" ]; then\\n'
    '      cp \\"$SEED_SRC/$f\\" \\"$SEED_DST/$f\\"\\n'
    '    fi\\n'
    '  done\\n'
    'fi\\n'
)

pbxproj = f"""// !$*UTF8*$!
{{
\tarchiveVersion = 1;
\tclasses = {{
\t}};
\tobjectVersion = 56;
\tobjects = {{

/* Begin PBXBuildFile section */
{chr(10).join(pbx_build_files)}
/* End PBXBuildFile section */

/* Begin PBXCopyFilesBuildPhase section */
\t\t{embed_phase_id} /* Embed Frameworks */ = {{
\t\t\tisa = PBXCopyFilesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tdstPath = "";
\t\t\tdstSubfolderSpec = 10;
\t\t\tfiles = (
{chr(10).join(embed_build_ids)}
\t\t\t);
\t\t\tname = "Embed Frameworks";
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXCopyFilesBuildPhase section */

/* Begin PBXFileReference section */
{chr(10).join(pbx_file_refs)}
/* End PBXFileReference section */

/* Begin PBXFrameworksBuildPhase section */
\t\t{frameworks_phase_id} /* Frameworks */ = {{
\t\t\tisa = PBXFrameworksBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
{chr(10).join(frameworks_build_ids)}
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXFrameworksBuildPhase section */

/* Begin PBXGroup section */
\t\t{main_group_id} = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
{chr(10).join(group_children)}
\t\t\t\t{products_group_id} /* Products */,
\t\t\t);
\t\t\tsourceTree = "<group>";
\t\t}};
\t\t{products_group_id} /* Products */ = {{
\t\t\tisa = PBXGroup;
\t\t\tchildren = (
\t\t\t\t{product_ref} /* Playbits.app */,
\t\t\t);
\t\t\tname = Products;
\t\t\tsourceTree = "<group>";
\t\t}};
/* End PBXGroup section */

/* Begin PBXNativeTarget section */
\t\t{target_id} /* Playbits */ = {{
\t\t\tisa = PBXNativeTarget;
\t\t\tbuildConfigurationList = {target_cfg_list_id} /* Build configuration list for PBXNativeTarget "Playbits" */;
\t\t\tbuildPhases = (
\t\t\t\t{sources_phase_id} /* Sources */,
\t\t\t\t{frameworks_phase_id} /* Frameworks */,
\t\t\t\t{resources_phase_id} /* Resources */,
\t\t\t\t{embed_phase_id} /* Embed Frameworks */,
\t\t\t\t{seed_phase_id} /* Copy Seed Consoles */,
\t\t\t);
\t\t\tbuildRules = (
\t\t\t);
\t\t\tdependencies = (
\t\t\t);
\t\t\tname = Playbits;
\t\t\tproductName = Playbits;
\t\t\tproductReference = {product_ref} /* Playbits.app */;
\t\t\tproductType = "com.apple.product-type.application";
\t\t}};
/* End PBXNativeTarget section */

/* Begin PBXProject section */
\t\t{project_id} /* Project object */ = {{
\t\t\tisa = PBXProject;
\t\t\tattributes = {{
\t\t\t\tBuildIndependentTargetsInParallel = 1;
\t\t\t\tLastSwiftUpdateCheck = 1600;
\t\t\t\tLastUpgradeCheck = 1600;
\t\t\t\tTargetAttributes = {{
\t\t\t\t\t{target_id} = {{
\t\t\t\t\t\tCreatedOnToolsVersion = 16.0;
\t\t\t\t\t\tDevelopmentTeam = "{DEV_TEAM}";
\t\t\t\t\t\tProvisioningStyle = Automatic;
\t\t\t\t\t}};
\t\t\t\t}};
\t\t\t}};
\t\t\tbuildConfigurationList = {proj_cfg_list_id} /* Build configuration list for PBXProject "Playbits" */;
\t\t\tcompatibilityVersion = "Xcode 14.0";
\t\t\tdevelopmentRegion = en;
\t\t\thasScannedForEncodings = 0;
\t\t\tknownRegions = (
\t\t\t\ten,
\t\t\t\tBase,
\t\t\t);
\t\t\tmainGroup = {main_group_id};
\t\t\tproductRefGroup = {products_group_id} /* Products */;
\t\t\tprojectDirPath = "";
\t\t\tprojectRoot = "";
\t\t\ttargets = (
\t\t\t\t{target_id} /* Playbits */,
\t\t\t);
\t\t}};
/* End PBXProject section */

/* Begin PBXResourcesBuildPhase section */
\t\t{resources_phase_id} /* Resources */ = {{
\t\t\tisa = PBXResourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
{chr(10).join(resources_build_ids)}
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXResourcesBuildPhase section */

/* Begin PBXShellScriptBuildPhase section */
\t\t{seed_phase_id} /* Copy Seed Consoles */ = {{
\t\t\tisa = PBXShellScriptBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
\t\t\t);
\t\t\tinputPaths = (
\t\t\t);
\t\t\tname = "Copy Seed Consoles";
\t\t\toutputPaths = (
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t\tshellPath = /bin/sh;
\t\t\tshellScript = "{seed_script}";
\t\t}};
/* End PBXShellScriptBuildPhase section */

/* Begin PBXSourcesBuildPhase section */
\t\t{sources_phase_id} /* Sources */ = {{
\t\t\tisa = PBXSourcesBuildPhase;
\t\t\tbuildActionMask = 2147483647;
\t\t\tfiles = (
{chr(10).join(sources_build_ids)}
\t\t\t);
\t\t\trunOnlyForDeploymentPostprocessing = 0;
\t\t}};
/* End PBXSourcesBuildPhase section */

/* Begin XCBuildConfiguration section */
\t\t{proj_debug_id} /* Debug */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tALWAYS_SEARCH_USER_PATHS = NO;
\t\t\t\tCLANG_ENABLE_MODULES = YES;
\t\t\t\tCLANG_ENABLE_OBJC_ARC = YES;
\t\t\t\tDEBUG_INFORMATION_FORMAT = dwarf;
\t\t\t\tENABLE_TESTABILITY = YES;
\t\t\t\tGCC_OPTIMIZATION_LEVEL = 0;
\t\t\t\tMTL_ENABLE_DEBUG_INFO = INCLUDE_SOURCE;
\t\t\t\tONLY_ACTIVE_ARCH = YES;
\t\t\t\tSDKROOT = iphoneos;
\t\t\t\tSWIFT_ACTIVE_COMPILATION_CONDITIONS = DEBUG;
\t\t\t\tSWIFT_OPTIMIZATION_LEVEL = "-Onone";
\t\t\t}};
\t\t\tname = Debug;
\t\t}};
\t\t{proj_release_id} /* Release */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
\t\t\t\tALWAYS_SEARCH_USER_PATHS = NO;
\t\t\t\tCLANG_ENABLE_MODULES = YES;
\t\t\t\tCLANG_ENABLE_OBJC_ARC = YES;
\t\t\t\tDEBUG_INFORMATION_FORMAT = "dwarf-with-dsym";
\t\t\t\tENABLE_NS_ASSERTIONS = NO;
\t\t\t\tSDKROOT = iphoneos;
\t\t\t\tSWIFT_COMPILATION_MODE = wholemodule;
\t\t\t\tSWIFT_OPTIMIZATION_LEVEL = "-O";
\t\t\t}};
\t\t\tname = Release;
\t\t}};
\t\t{target_debug_id} /* Debug */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
{common_target_settings}
\t\t\t}};
\t\t\tname = Debug;
\t\t}};
\t\t{target_release_id} /* Release */ = {{
\t\t\tisa = XCBuildConfiguration;
\t\t\tbuildSettings = {{
{common_target_settings}
\t\t\t}};
\t\t\tname = Release;
\t\t}};
/* End XCBuildConfiguration section */

/* Begin XCConfigurationList section */
\t\t{proj_cfg_list_id} /* Build configuration list for PBXProject "Playbits" */ = {{
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t{proj_debug_id} /* Debug */,
\t\t\t\t{proj_release_id} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t}};
\t\t{target_cfg_list_id} /* Build configuration list for PBXNativeTarget "Playbits" */ = {{
\t\t\tisa = XCConfigurationList;
\t\t\tbuildConfigurations = (
\t\t\t\t{target_debug_id} /* Debug */,
\t\t\t\t{target_release_id} /* Release */,
\t\t\t);
\t\t\tdefaultConfigurationIsVisible = 0;
\t\t\tdefaultConfigurationName = Release;
\t\t}};
/* End XCConfigurationList section */

\t}};
\trootObject = {project_id} /* Project object */;
}}
"""

(PROJ_DIR / "project.pbxproj").write_text(pbxproj)
print(f"Generated {PROJ_DIR / 'project.pbxproj'} ({len(swift_files)} Swift files)")
