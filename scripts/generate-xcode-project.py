#!/usr/bin/env python3
"""Generate the native app/helper/WidgetKit project using only Python stdlib.

The shared Swift package supplies libraries; the widget links Shared alone.
Local signing settings belong in Xcode/Local.xcconfig (never committed).
"""
import hashlib
import json
import os
import re
from pathlib import Path
import plistlib

ROOT = Path(__file__).resolve().parent.parent
PROJECT = ROOT / 'ServerMonitor.xcodeproj'

def uid(name):
    return hashlib.sha1(name.encode()).hexdigest()[:24].upper()

def q(value):
    return json.dumps(str(value), ensure_ascii=False)

objects = []
def obj(key, isa, fields):
    identifier = uid(key)
    objects.append(f'\t\t{identifier} = {{ isa = {isa}; {fields} }};')
    return identifier

def refs(values):
    return '(' + ', '.join(values) + (',' if values else '') + ')'

def settings(values):
    return '{ ' + ' '.join(f'{key} = {q(value)};' for key, value in values.items()) + ' }'

project_id = uid('project')
products = []
file_refs = []
package = obj('package', 'XCLocalSwiftPackageReference', 'relativePath = .;')
terminal_package = obj('terminal-package', 'XCLocalSwiftPackageReference', 'relativePath = Vendor/SwiftTerm;')
config_ref = obj('base-config', 'PBXFileReference', 'lastKnownFileType = text.xcconfig; path = Xcode/Config.xcconfig; sourceTree = SOURCE_ROOT;')
file_refs.append(config_ref)

# Every target receives the exact same App Group string. A missing local setting
# generates no group entitlement; it is never filled with a made-up Team ID.
config_path = ROOT / 'Xcode' / 'Config.xcconfig'
config_path.parent.mkdir(exist_ok=True)
config_path.write_text('''// Generated defaults; edit Local.xcconfig for your own signing team.
MACOSX_DEPLOYMENT_TARGET = 15.0
SWIFT_VERSION = 6.0
CODE_SIGN_STYLE = Automatic
DEVELOPMENT_TEAM =
SERVERMONITOR_APP_GROUP =
SERVERMONITOR_WATCH_GROUP = group.local.servermonitor.watch
SERVERMONITOR_APP_ENTITLEMENTS = Xcode/App.entitlements
SERVERMONITOR_WIDGET_ENTITLEMENTS = Xcode/Widget.entitlements
#include? "Local.xcconfig"
#include? "../.build/XcodeConfig/Signing.xcconfig"
''')

plists = {
    'App': {'CFBundleDisplayName': 'SSH Mon', 'CFBundleIconFile': 'AppIcon', 'LSUIElement': True, 'NSPrincipalClass': 'NSApplication',
            'NSHighResolutionCapable': True, 'ServerMonitorAppGroup': '$(SERVERMONITOR_APP_GROUP)',
            'NSLocalNetworkUsageDescription': '通过 SSH 监控局域网 Linux 服务器，并在你开启时向 Apple Watch 共享监控快照。',
            'CFBundleURLTypes': [{'CFBundleURLName': 'local.servermonitor.prototype.host', 'CFBundleURLSchemes': ['servermonitor']}]},
    'Widget': {'CFBundleDisplayName': 'SSH Mon', 'ServerMonitorAppGroup': '$(SERVERMONITOR_APP_GROUP)',
               'NSExtension': {'NSExtensionPointIdentifier': 'com.apple.widgetkit-extension'}},
}
for name, extra in plists.items():
    common = {'CFBundleIdentifier': '$(PRODUCT_BUNDLE_IDENTIFIER)', 'CFBundleExecutable': '$(EXECUTABLE_NAME)',
              'CFBundleName': '$(PRODUCT_NAME)', 'CFBundlePackageType': 'APPL' if name == 'App' else 'XPC!',
              'CFBundleShortVersionString': '0.6.0', 'CFBundleVersion': '26', 'LSMinimumSystemVersion': '15.0'}
    common.update(extra)
    (ROOT / 'Xcode' / f'{name}-Info.plist').write_bytes(plistlib.dumps(common, sort_keys=False))

(ROOT / 'Xcode' / 'Watch-Info.plist').write_bytes(plistlib.dumps({
    'CFBundleIdentifier': '$(PRODUCT_BUNDLE_IDENTIFIER)', 'CFBundleExecutable': '$(EXECUTABLE_NAME)',
    'CFBundleName': '$(PRODUCT_NAME)', 'CFBundleDisplayName': 'SSH Mon', 'CFBundlePackageType': 'APPL',
    'CFBundleShortVersionString': '0.3.0', 'CFBundleVersion': '12',
    # Watch-only has no iOS companion. Declaring both launch modes prevents installation.
    'WKApplication': True, 'WKWatchOnly': True,
    'WKPrefersNetworkUponForeground': True,
    'NSLocalNetworkUsageDescription': '读取你开启的 Mac 监控共享服务。',
    'NSAppTransportSecurity': {'NSAllowsLocalNetworking': True},
    'WatchAppGroup': '$(SERVERMONITOR_WATCH_GROUP)',
    'WatchKeychainGroup': '$(AppIdentifierPrefix)local.servermonitor.watch.shared',
    'CFBundleURLTypes': [{'CFBundleURLName': 'local.servermonitor.watch.host', 'CFBundleURLSchemes': ['servermonitor-watch']}],
}, sort_keys=False))

(ROOT / 'Xcode' / 'WatchWidget-Info.plist').write_bytes(plistlib.dumps({
    'CFBundleIdentifier': '$(PRODUCT_BUNDLE_IDENTIFIER)', 'CFBundleExecutable': '$(EXECUTABLE_NAME)',
    'CFBundleName': '$(PRODUCT_NAME)', 'CFBundleDisplayName': 'SSH Mon', 'CFBundlePackageType': 'XPC!',
    'CFBundleShortVersionString': '0.3.0', 'CFBundleVersion': '12',
    'NSExtension': {'NSExtensionPointIdentifier': 'com.apple.widgetkit-extension'},
    'NSAppTransportSecurity': {'NSAllowsLocalNetworking': True},
    'NSLocalNetworkUsageDescription': '读取你开启的 Mac 监控共享服务。',
    'WatchAppGroup': '$(SERVERMONITOR_WATCH_GROUP)',
    'WatchKeychainGroup': '$(AppIdentifierPrefix)local.servermonitor.watch.shared',
}, sort_keys=False))

# Checked-in entitlement baselines contain no team-specific identifiers.
# The actual signing inputs live under .build, so a local Team ID never edits
# tracked source files. Run this generator before opening a fresh Xcode project.
local = ROOT / 'Xcode' / 'Local.xcconfig'
local_text = local.read_text() if local.exists() else ''
def local_setting(key):
    if key in os.environ:
        return os.environ[key].strip()
    for line in local_text.splitlines():
        line = line.partition('//')[0]
        match = re.fullmatch(r'\s*' + key + r'\s*=\s*(.*?)\s*', line)
        if match:
            return match.group(1).strip().strip('"')
    return ''
team, group = local_setting('DEVELOPMENT_TEAM'), local_setting('SERVERMONITOR_APP_GROUP')
if group and (not re.fullmatch(r'[A-Z0-9]{10}', team) or not group.startswith(team + '.') or '$' in group):
    raise SystemExit('macOS App Group 必须使用你的真实 Team ID 前缀；请配置 DEVELOPMENT_TEAM 和 SERVERMONITOR_APP_GROUP。')
if os.environ.get('CODE_SIGNING_ALLOWED') == 'YES' and (not team or not group):
    raise SystemExit('签名小组件构建需要真实 DEVELOPMENT_TEAM 与 SERVERMONITOR_APP_GROUP；先配置 Xcode/Local.xcconfig。')
entitlement_directory = ROOT / '.build' / 'XcodeConfig'
entitlement_directory.mkdir(parents=True, exist_ok=True)
signing_xcconfig = entitlement_directory / 'Signing.xcconfig'
for name, sandbox in [('App', False), ('Widget', True)]:
    baseline = {'com.apple.security.app-sandbox': True} if sandbox else {}
    (ROOT / 'Xcode' / f'{name}.entitlements').write_bytes(plistlib.dumps(baseline))
    values = dict(baseline)
    if group:
        values['com.apple.security.application-groups'] = [group]
    (entitlement_directory / f'{name}.entitlements').write_bytes(plistlib.dumps(values))
if group:
    signing_xcconfig.write_text('''// Generated team App Group entitlement overrides (gitignored).
SERVERMONITOR_APP_ENTITLEMENTS = .build/XcodeConfig/App.entitlements
SERVERMONITOR_WIDGET_ENTITLEMENTS = .build/XcodeConfig/Widget.entitlements
''')
elif signing_xcconfig.exists():
    signing_xcconfig.unlink()

for name in ['Watch', 'WatchWidget']:
    (ROOT / 'Xcode' / f'{name}.entitlements').write_bytes(plistlib.dumps({
        'com.apple.security.application-groups': ['$(SERVERMONITOR_WATCH_GROUP)'],
        'keychain-access-groups': ['$(AppIdentifierPrefix)local.servermonitor.watch.shared'],
    }))

specs = [
    ('ServerMonitorApp', 'Sources/ServerMonitorApp', 'SSH Mon.app', 'wrapper.application', 'com.apple.product-type.application', ['ServerMonitorCore', 'ServerMonitorShared', 'ServerMonitorPersistence', 'SwiftTerm']),
    ('ServerMonitorAskpass', 'Sources/ServerMonitorAskpass', 'ServerMonitorAskpass', 'compiled.mach-o.executable', 'com.apple.product-type.tool', ['ServerMonitorCore']),
    ('ServerMonitorWidget', 'Sources/ServerMonitorWidget', 'ServerMonitorWidget.appex', 'wrapper.app-extension', 'com.apple.product-type.app-extension', ['ServerMonitorShared']),
    ('ServerMonitorWatch', 'Watch/ServerMonitorWatch', 'ServerMonitorWatch.app', 'wrapper.application', 'com.apple.product-type.application', ['ServerMonitorShared']),
    ('ServerMonitorWatchWidget', 'Watch/ServerMonitorWatchWidget', 'ServerMonitorWatchWidget.appex', 'wrapper.app-extension', 'com.apple.product-type.app-extension', ['ServerMonitorShared']),
]
targets = []
source_references = {}
for name, source_path, product, file_type, product_type, libraries in specs:
    sources = []
    paths = list((ROOT / source_path).glob('*.swift'))
    if name in ('ServerMonitorWatch', 'ServerMonitorWatchWidget'):
        paths += list((ROOT / 'Watch' / 'Shared').glob('*.swift'))
    for path in sorted(paths):
        relative = path.relative_to(ROOT).as_posix()
        if relative not in source_references:
            source_references[relative] = obj('file:' + relative, 'PBXFileReference', f'lastKnownFileType = sourcecode.swift; path = {q(relative)}; sourceTree = SOURCE_ROOT;')
            file_refs.append(source_references[relative])
        reference = source_references[relative]
        sources.append(obj('build:' + name + ':' + relative, 'PBXBuildFile', f'fileRef = {reference};'))
    product_ref = obj('product:' + name, 'PBXFileReference', f'explicitFileType = {q(file_type)}; includeInIndex = 0; path = {q(product)}; sourceTree = BUILT_PRODUCTS_DIR;')
    products.append(product_ref)
    dependencies, frameworks = [], []
    for library in libraries:
        dependency = obj(f'lib:{name}:{library}', 'XCSwiftPackageProductDependency', f'package = {terminal_package if library == "SwiftTerm" else package}; productName = {library};')
        dependencies.append(dependency)
        frameworks.append(obj(f'link:{name}:{library}', 'PBXBuildFile', f'productRef = {dependency};'))
    source_phase = obj('sources:' + name, 'PBXSourcesBuildPhase', f'buildActionMask = 2147483647; files = {refs(sources)}; runOnlyForDeploymentPostprocessing = 0;')
    framework_phase = obj('frameworks:' + name, 'PBXFrameworksBuildPhase', f'buildActionMask = 2147483647; files = {refs(frameworks)}; runOnlyForDeploymentPostprocessing = 0;')
    phases = [source_phase, framework_phase]
    native_dependencies = []
    if name == 'ServerMonitorApp':
        if (ROOT / 'Xcode' / 'AppIcon.icns').exists():
            icon_ref = obj('file:Xcode/AppIcon.icns', 'PBXFileReference', 'lastKnownFileType = image.icns; path = Xcode/AppIcon.icns; sourceTree = SOURCE_ROOT;')
            file_refs.append(icon_ref)
            icon_build = obj('build:ServerMonitorApp:AppIcon.icns', 'PBXBuildFile', f'fileRef = {icon_ref};')
            phases.append(obj('resources:ServerMonitorApp', 'PBXResourcesBuildPhase', f'buildActionMask = 2147483647; files = ({icon_build},); runOnlyForDeploymentPostprocessing = 0;'))
        for child, destination, subfolder in [('ServerMonitorAskpass', 'Contents/Helpers', '1'), ('ServerMonitorWidget', '', '13')]:
            proxy = obj('proxy:' + child, 'PBXContainerItemProxy', f'containerPortal = {project_id}; proxyType = 1; remoteGlobalIDString = {uid("target:" + child)}; remoteInfo = {child};')
            native_dependencies.append(obj('dependency:' + child, 'PBXTargetDependency', f'target = {uid("target:" + child)}; targetProxy = {proxy};'))
            embed = obj('embed:' + child, 'PBXBuildFile', f'fileRef = {uid("product:" + child)}; settings = {{ ATTRIBUTES = (CodeSignOnCopy, RemoveHeadersOnCopy,); }};')
            phases.append(obj('copy:' + child, 'PBXCopyFilesBuildPhase', f'buildActionMask = 2147483647; dstPath = {q(destination)}; dstSubfolderSpec = {subfolder}; files = ({embed},); name = {q("Embed " + child)}; runOnlyForDeploymentPostprocessing = 0;'))
    if name == 'ServerMonitorWatch':
        child = 'ServerMonitorWatchWidget'
        proxy = obj('proxy:' + child, 'PBXContainerItemProxy', f'containerPortal = {project_id}; proxyType = 1; remoteGlobalIDString = {uid("target:" + child)}; remoteInfo = {child};')
        native_dependencies.append(obj('dependency:' + child, 'PBXTargetDependency', f'target = {uid("target:" + child)}; targetProxy = {proxy};'))
        embed = obj('embed:' + child, 'PBXBuildFile', f'fileRef = {uid("product:" + child)}; settings = {{ ATTRIBUTES = (CodeSignOnCopy, RemoveHeadersOnCopy,); }};')
        phases.append(obj('copy:' + child, 'PBXCopyFilesBuildPhase', f'buildActionMask = 2147483647; dstPath = ""; dstSubfolderSpec = 13; files = ({embed},); name = "Embed Watch Widgets"; runOnlyForDeploymentPostprocessing = 0;'))
    base = {'PRODUCT_NAME': 'SSH Mon' if name == 'ServerMonitorApp' else name,
            'PRODUCT_BUNDLE_IDENTIFIER': {'ServerMonitorApp': 'local.servermonitor.prototype', 'ServerMonitorAskpass': 'local.servermonitor.askpass', 'ServerMonitorWidget': 'local.servermonitor.prototype.widgets', 'ServerMonitorWatch': 'local.servermonitor.watch', 'ServerMonitorWatchWidget': 'local.servermonitor.watch.widgets'}[name],
            'SWIFT_STRICT_CONCURRENCY': 'complete', 'ALWAYS_SEARCH_USER_PATHS': 'NO', 'ENABLE_HARDENED_RUNTIME': 'YES', 'SDKROOT': 'macosx',
            'SKIP_INSTALL': 'NO' if name == 'ServerMonitorApp' else 'YES'}
    if name == 'ServerMonitorApp':
        base.update({'INFOPLIST_FILE': 'Xcode/App-Info.plist', 'EXECUTABLE_NAME': 'ServerMonitorApp', 'ENABLE_APP_SANDBOX': 'NO', 'CODE_SIGN_ENTITLEMENTS': '$(SERVERMONITOR_APP_ENTITLEMENTS)'})
    elif name == 'ServerMonitorWidget':
        base.update({'INFOPLIST_FILE': 'Xcode/Widget-Info.plist', 'ENABLE_APP_SANDBOX': 'YES', 'CODE_SIGN_ENTITLEMENTS': '$(SERVERMONITOR_WIDGET_ENTITLEMENTS)', 'APPLICATION_EXTENSION_API_ONLY': 'YES', 'SWIFT_EMIT_LOC_STRINGS': 'YES'})
    elif name in ('ServerMonitorWatch', 'ServerMonitorWatchWidget'):
        watch_kind = 'Watch' if name == 'ServerMonitorWatch' else 'WatchWidget'
        base.update({'INFOPLIST_FILE': f'Xcode/{watch_kind}-Info.plist', 'SDKROOT': 'watchos',
                     'WATCHOS_DEPLOYMENT_TARGET': '10.0', 'SUPPORTED_PLATFORMS': 'watchos watchsimulator',
                     'TARGETED_DEVICE_FAMILY': '4', 'SKIP_INSTALL': 'NO' if watch_kind == 'Watch' else 'YES', 'ENABLE_HARDENED_RUNTIME': 'NO',
                     'CODE_SIGN_ENTITLEMENTS': f'Xcode/{watch_kind}.entitlements',
                     'SWIFT_EMIT_LOC_STRINGS': 'YES'})
        if watch_kind == 'WatchWidget':
            base['APPLICATION_EXTENSION_API_ONLY'] = 'YES'
    else:
        base.update({'CREATE_INFOPLIST_SECTION_IN_BINARY': 'YES', 'GENERATE_INFOPLIST_FILE': 'YES'})
    configurations = []
    for configuration in ['Debug', 'Release']:
        values = dict(base)
        values.update({'SWIFT_OPTIMIZATION_LEVEL': '-Onone' if configuration == 'Debug' else '-O', 'DEBUG_INFORMATION_FORMAT': 'dwarf' if configuration == 'Debug' else 'dwarf-with-dsym', 'ONLY_ACTIVE_ARCH': 'YES' if configuration == 'Debug' else 'NO'})
        configurations.append(obj(f'config:{name}:{configuration}', 'XCBuildConfiguration', f'baseConfigurationReference = {config_ref}; buildSettings = {settings(values)}; name = {configuration};'))
    configuration_list = obj('configs:' + name, 'XCConfigurationList', f'buildConfigurations = {refs(configurations)}; defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
    targets.append(obj('target:' + name, 'PBXNativeTarget', f'buildConfigurationList = {configuration_list}; buildPhases = {refs(phases)}; buildRules = (); dependencies = {refs(native_dependencies)}; name = {name}; packageProductDependencies = {refs(dependencies)}; productName = {q(product)}; productReference = {product_ref}; productType = {q(product_type)};'))

product_group = obj('products', 'PBXGroup', f'children = {refs(products)}; name = Products; sourceTree = "<group>";')
main_group = obj('main', 'PBXGroup', f'children = {refs(file_refs + [product_group])}; sourceTree = "<group>";')
project_configurations = []
for configuration in ['Debug', 'Release']:
    project_configurations.append(obj('project-config:' + configuration, 'XCBuildConfiguration', f'baseConfigurationReference = {config_ref}; buildSettings = {{}}; name = {configuration};'))
project_configs = obj('project-configs', 'XCConfigurationList', f'buildConfigurations = {refs(project_configurations)}; defaultConfigurationIsVisible = 0; defaultConfigurationName = Release;')
obj('project', 'PBXProject', f'attributes = {{ BuildIndependentTargetsInParallel = YES; LastUpgradeCheck = 2600; }}; buildConfigurationList = {project_configs}; compatibilityVersion = "Xcode 14.0"; developmentRegion = en; hasScannedForEncodings = 0; knownRegions = (en, Base, "zh-Hans",); mainGroup = {main_group}; packageReferences = ({package}, {terminal_package},); productRefGroup = {product_group}; projectDirPath = ""; projectRoot = ""; targets = {refs(targets)};')
PROJECT.mkdir(exist_ok=True)
(PROJECT / 'project.pbxproj').write_text('// !$*UTF8*$!\n{ archiveVersion = 1; classes = {}; objectVersion = 56; objects = {\n' + '\n'.join(objects) + f'\n\t}}; rootObject = {project_id};\n}}\n')
scheme_directory = PROJECT / 'xcshareddata' / 'xcschemes'
scheme_directory.mkdir(parents=True, exist_ok=True)
(scheme_directory / 'ServerMonitor.xcscheme').write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2600" version="1.3">
  <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForArchiving="YES" buildForAnalyzing="YES" buildForProfiling="YES"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{uid('target:ServerMonitorApp')}" BuildableName="SSH Mon.app" BlueprintName="ServerMonitorApp" ReferencedContainer="container:ServerMonitor.xcodeproj"/></BuildActionEntry></BuildActionEntries></BuildAction>
  <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="NO"><BuildableProductRunnable runnableDebuggingMode="0"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{uid('target:ServerMonitorApp')}" BuildableName="SSH Mon.app" BlueprintName="ServerMonitorApp" ReferencedContainer="container:ServerMonitor.xcodeproj"/></BuildableProductRunnable></LaunchAction>
  <ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"/>
  <AnalyzeAction buildConfiguration="Debug"/>
  <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
''')
print(PROJECT)

# Watch is a separate watch-only app. It is never embedded into the macOS app.
mac_scheme = (scheme_directory / 'ServerMonitor.xcscheme').read_text()
watch_scheme = mac_scheme.replace(uid('target:ServerMonitorApp'), uid('target:ServerMonitorWatch'))
watch_scheme = watch_scheme.replace('SSH Mon.app', 'ServerMonitorWatch.app').replace('BlueprintName="ServerMonitorApp"', 'BlueprintName="ServerMonitorWatch"')
(scheme_directory / 'ServerMonitorWatch.xcscheme').write_text(watch_scheme)
