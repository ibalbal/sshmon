#!/usr/bin/env python3
"""Generate an isolated native Xcode app; no changes to the SSHMon project."""
import hashlib
import json
import plistlib
from pathlib import Path

root = Path(__file__).resolve().parent
project = root / 'AppleVPNProbe.xcodeproj'
project.mkdir(exist_ok=True)
identifier = lambda text: hashlib.sha1(text.encode()).hexdigest()[:24].upper()
quote = lambda text: json.dumps(str(text), ensure_ascii=False)
array = lambda values: '(' + ', '.join(values) + (',' if values else '') + ')'
objects = []

def obj(name, isa, body):
    key = identifier(name)
    objects.append(f'{key} = {{ isa = {isa}; {body} }};')
    return key

def settings(values):
    return '{ ' + ' '.join(f'{key} = {quote(value)};' for key, value in values.items()) + ' }'

files, builds = [], []
for path in sorted((root / 'Sources').rglob('*.swift')):
    ref = obj(str(path), 'PBXFileReference', f'lastKnownFileType = sourcecode.swift; path = {quote(path.relative_to(root))}; sourceTree = SOURCE_ROOT;')
    files.append(ref)
    builds.append(obj('build:' + str(path), 'PBXBuildFile', f'fileRef = {ref};'))
product = obj('product', 'PBXFileReference', 'explicitFileType = wrapper.application; path = "SSHMon Apple VPN Probe.app"; sourceTree = BUILT_PRODUCTS_DIR;')
config = obj('config', 'PBXFileReference', 'lastKnownFileType = text.xcconfig; path = Config.xcconfig; sourceTree = SOURCE_ROOT;')
products = obj('products', 'PBXGroup', f'children = {array([product])}; name = Products; sourceTree = "<group>";')
group = obj('root', 'PBXGroup', f'children = {array(files + [config, products])}; sourceTree = "<group>";')
sources = obj('sources', 'PBXSourcesBuildPhase', f'buildActionMask = 2147483647; files = {array(builds)}; runOnlyForDeploymentPostprocessing = 0;')
frameworks = obj('frameworks', 'PBXFrameworksBuildPhase', 'buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0;')
resources = obj('resources', 'PBXResourcesBuildPhase', 'buildActionMask = 2147483647; files = (); runOnlyForDeploymentPostprocessing = 0;')
target_configs, project_configs = [], []
for mode in ['Debug', 'Release']:
    values = {
        'PRODUCT_NAME': 'SSHMon Apple VPN Probe', 'EXECUTABLE_NAME': 'AppleVPNProbe',
        'PRODUCT_BUNDLE_IDENTIFIER': 'com.sshmon.AppleVPNProbe',
        'INFOPLIST_FILE': 'Info.plist', 'SWIFT_VERSION': '6.0', 'MACOSX_DEPLOYMENT_TARGET': '15.0',
        'SDKROOT': 'macosx', 'CODE_SIGN_STYLE': 'Automatic', 'CODE_SIGN_ENTITLEMENTS': 'Probe.entitlements',
        'ENABLE_APP_SANDBOX': 'NO', 'ENABLE_HARDENED_RUNTIME': 'YES',
        'SWIFT_OPTIMIZATION_LEVEL': '-Onone' if mode == 'Debug' else '-O',
        'SWIFT_STRICT_CONCURRENCY': 'complete',
        'CLANG_MODULE_CACHE_PATH': '$(PROJECT_DIR)/../../.build/apple-vpn-module-cache'
    }
    target_configs.append(obj('target:' + mode, 'XCBuildConfiguration', f'baseConfigurationReference = {config}; buildSettings = {settings(values)}; name = {mode};'))
    project_configs.append(obj('project:' + mode, 'XCBuildConfiguration', f'buildSettings = {{}}; name = {mode};'))
target_list = obj('target-list', 'XCConfigurationList', f'buildConfigurations = {array(target_configs)}; defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug;')
project_list = obj('project-list', 'XCConfigurationList', f'buildConfigurations = {array(project_configs)}; defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug;')
target = obj('target', 'PBXNativeTarget', f'buildConfigurationList = {target_list}; buildPhases = {array([sources, frameworks, resources])}; buildRules = (); dependencies = (); name = AppleVPNProbe; productName = "SSHMon Apple VPN Probe"; productReference = {product}; productType = "com.apple.product-type.application";')
project_ref = obj('project', 'PBXProject', f'attributes = {{ LastUpgradeCheck = 2600; TargetAttributes = {{ {target} = {{ CreatedOnToolsVersion = 26.0; SystemCapabilities = {{ com.apple.VPNLite = {{ enabled = 1; }}; }}; }}; }}; }}; buildConfigurationList = {project_list}; compatibilityVersion = "Xcode 15.0"; developmentRegion = en; knownRegions = (en, Base); mainGroup = {group}; productRefGroup = {products}; projectDirPath = ""; projectRoot = ""; targets = {array([target])};')
(project / 'project.pbxproj').write_text('// !$*UTF8*$!\n{ archiveVersion = 1; classes = {}; objectVersion = 60; objects = {\n' + '\n'.join(objects) + f'\n}}; rootObject = {project_ref}; }}\n')
scheme_dir = project / 'xcshareddata' / 'xcschemes'
scheme_dir.mkdir(parents=True, exist_ok=True)
ref = f'<BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{target}" BuildableName="SSHMon Apple VPN Probe.app" BlueprintName="AppleVPNProbe" ReferencedContainer="container:AppleVPNProbe.xcodeproj"/>'
(scheme_dir / 'AppleVPNProbe.xcscheme').write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2600" version="1.3"><BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForProfiling="YES" buildForArchiving="YES" buildForAnalyzing="YES">{ref}</BuildActionEntry></BuildActionEntries></BuildAction><LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="YES"><BuildableProductRunnable runnableDebuggingMode="0">{ref}</BuildableProductRunnable></LaunchAction><ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"><BuildableProductRunnable runnableDebuggingMode="0">{ref}</BuildableProductRunnable></ProfileAction><AnalyzeAction buildConfiguration="Debug"/><ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/></Scheme>''')
(root / 'Config.xcconfig').write_text('CODE_SIGN_STYLE = Automatic\nDEVELOPMENT_TEAM =\n#include? "Local.xcconfig"\n')
(root / 'Probe.entitlements').write_bytes(plistlib.dumps({'com.apple.developer.networking.vpn.api': ['allow-vpn']}))
(root / 'Info.plist').write_bytes(plistlib.dumps({
    'CFBundleIdentifier': '$(PRODUCT_BUNDLE_IDENTIFIER)', 'CFBundleExecutable': '$(EXECUTABLE_NAME)',
    'CFBundleName': '$(PRODUCT_NAME)', 'CFBundlePackageType': 'APPL',
    'CFBundleShortVersionString': '0.1.0', 'CFBundleVersion': '1',
    'LSMinimumSystemVersion': '15.0', 'NSPrincipalClass': 'NSApplication',
    'NSLocalNetworkUsageDescription': '验证 Apple 原生 IPsec 通道和内网 SSH 服务的连通性。'
}))
print(project)
