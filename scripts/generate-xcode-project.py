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
PROJECT = ROOT / 'SSHMon.xcodeproj'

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
    def fmt(val):
        if isinstance(val, (list, tuple)):
            return '(' + ', '.join(q(item) for item in val) + ',)'
        return q(val)
    return '{ ' + ' '.join(f'{key} = {fmt(value)};' for key, value in values.items()) + ' }'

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
IPHONEOS_DEPLOYMENT_TARGET = 17.0
SWIFT_VERSION = 6.0
CODE_SIGN_STYLE = Automatic
ENABLE_USER_SCRIPT_SANDBOXING = NO
DEVELOPMENT_TEAM =
SSHMON_IOS_BUNDLE_ID = com.sshmon.ios
SSHMON_WATCH_BUNDLE_ID = $(SSHMON_IOS_BUNDLE_ID).watchkitapp
SSHMON_EMBED_WATCH = NO
SSHMON_APP_GROUP =
SSHMON_IOS_GROUP = group.com.sshmon.ios
SSHMON_WATCH_GROUP = group.com.sshmon.watch
SSHMON_APP_ENTITLEMENTS = Xcode/App.entitlements
SSHMON_WIDGET_ENTITLEMENTS = Xcode/Widget.entitlements
SSHMON_IOS_ENTITLEMENTS = Xcode/IOS.entitlements
SSHMON_IOS_WIDGET_ENTITLEMENTS = Xcode/IOSWidget.entitlements
SSHMON_WATCH_ENTITLEMENTS = Xcode/Watch.entitlements
SSHMON_WATCH_WIDGET_ENTITLEMENTS = Xcode/WatchWidget.entitlements
#include? "Local.xcconfig"
#include? "../.build/XcodeConfig/Signing.xcconfig"
''')

plists = {
    'App': {'CFBundleDisplayName': 'SSH Mon', 'CFBundleIconFile': 'AppIcon', 'LSUIElement': True, 'NSPrincipalClass': 'NSApplication',
            'NSHighResolutionCapable': True, 'SSHMonAppGroup': '$(SSHMON_APP_GROUP)',
            'NSLocalNetworkUsageDescription': '用于在局域网内通过 SSH 监控服务器、建立 P2P 加密组网直连，并在开启时向 Apple Watch 共享监控快照。',
            'NSBonjourServices': ['_sshmon-mesh._udp'],
            'CFBundleURLTypes': [{'CFBundleURLName': 'com.sshmon.mac.host', 'CFBundleURLSchemes': ['sshmon']}]},
    'Widget': {'CFBundleDisplayName': 'SSH Mon', 'SSHMonAppGroup': '$(SSHMON_APP_GROUP)',
               'NSExtension': {'NSExtensionPointIdentifier': 'com.apple.widgetkit-extension'}},
}
for name, extra in plists.items():
    common = {'CFBundleIdentifier': '$(PRODUCT_BUNDLE_IDENTIFIER)', 'CFBundleExecutable': '$(EXECUTABLE_NAME)',
              'CFBundleName': '$(PRODUCT_NAME)', 'CFBundlePackageType': 'APPL' if name == 'App' else 'XPC!',
              'CFBundleShortVersionString': '0.6.1', 'CFBundleVersion': '27', 'LSMinimumSystemVersion': '15.0'}
    common.update(extra)
    (ROOT / 'Xcode' / f'{name}-Info.plist').write_bytes(plistlib.dumps(common, sort_keys=False))

(ROOT / 'Xcode' / 'IOS-Info.plist').write_bytes(plistlib.dumps({
    'CFBundleIdentifier': '$(PRODUCT_BUNDLE_IDENTIFIER)', 'CFBundleExecutable': '$(EXECUTABLE_NAME)',
    'CFBundleName': '$(PRODUCT_NAME)', 'CFBundleDisplayName': 'SSH Mon', 'CFBundlePackageType': 'APPL',
    'CFBundleShortVersionString': '0.7.0', 'CFBundleVersion': '28',
    'LSRequiresIPhoneOS': True,
    'UILaunchScreen': {},
    'UISupportedInterfaceOrientations': [
        'UIInterfaceOrientationPortrait',
        'UIInterfaceOrientationLandscapeLeft',
        'UIInterfaceOrientationLandscapeRight',
    ],
    'UISupportedInterfaceOrientations~ipad': [
        'UIInterfaceOrientationPortrait',
        'UIInterfaceOrientationPortraitUpsideDown',
        'UIInterfaceOrientationLandscapeLeft',
        'UIInterfaceOrientationLandscapeRight',
    ],
    'UIBackgroundModes': ['remote-notification'],
    'NSLocalNetworkUsageDescription': '通过 SSH 与加密组网连接你的局域网或内网服务器。',
    'NSAppTransportSecurity': {'NSAllowsLocalNetworking': True},
    'IOSAppGroup': '$(SSHMON_IOS_GROUP)',
    'SSHMonAppGroup': '$(SSHMON_IOS_GROUP)',
    'CFBundleURLTypes': [{'CFBundleURLName': 'com.sshmon.ios.host', 'CFBundleURLSchemes': ['sshmon']}],
}, sort_keys=False))

(ROOT / 'Xcode' / 'IOSWidget-Info.plist').write_bytes(plistlib.dumps({
    'CFBundleIdentifier': '$(PRODUCT_BUNDLE_IDENTIFIER)', 'CFBundleExecutable': '$(EXECUTABLE_NAME)',
    'CFBundleName': '$(PRODUCT_NAME)', 'CFBundleDisplayName': 'SSH Mon', 'CFBundlePackageType': 'XPC!',
    'CFBundleShortVersionString': '0.7.0', 'CFBundleVersion': '28',
    'NSExtension': {'NSExtensionPointIdentifier': 'com.apple.widgetkit-extension'},
    'IOSAppGroup': '$(SSHMON_IOS_GROUP)',
    'SSHMonAppGroup': '$(SSHMON_IOS_GROUP)',
}, sort_keys=False))

(ROOT / 'Xcode' / 'Watch-Info.plist').write_bytes(plistlib.dumps({
    'CFBundleIdentifier': '$(PRODUCT_BUNDLE_IDENTIFIER)', 'CFBundleExecutable': '$(EXECUTABLE_NAME)',
    'CFBundleName': '$(PRODUCT_NAME)', 'CFBundleDisplayName': 'SSH Mon', 'CFBundlePackageType': 'APPL',
    'CFBundleShortVersionString': '0.3.0', 'CFBundleVersion': '12',
    'WKApplication': True,
    'WKCompanionAppBundleIdentifier': '$(SSHMON_IOS_BUNDLE_ID)',
    'WKRunsIndependentlyOfCompanionApp': True,
    'WKPrefersNetworkUponForeground': True,
    'NSLocalNetworkUsageDescription': '读取你开启的监控共享服务。',
    'NSAppTransportSecurity': {'NSAllowsLocalNetworking': True},
    'WatchAppGroup': '$(SSHMON_WATCH_GROUP)',
    'WatchKeychainGroup': '$(AppIdentifierPrefix)com.sshmon.watch.shared',
    'CFBundleURLTypes': [{'CFBundleURLName': 'com.sshmon.watch.host', 'CFBundleURLSchemes': ['sshmon-watch']}],
}, sort_keys=False))

(ROOT / 'Xcode' / 'WatchWidget-Info.plist').write_bytes(plistlib.dumps({
    'CFBundleIdentifier': '$(PRODUCT_BUNDLE_IDENTIFIER)', 'CFBundleExecutable': '$(EXECUTABLE_NAME)',
    'CFBundleName': '$(PRODUCT_NAME)', 'CFBundleDisplayName': 'SSH Mon', 'CFBundlePackageType': 'XPC!',
    'CFBundleShortVersionString': '0.3.0', 'CFBundleVersion': '12',
    'NSExtension': {'NSExtensionPointIdentifier': 'com.apple.widgetkit-extension'},
    'NSAppTransportSecurity': {'NSAllowsLocalNetworking': True},
    'NSLocalNetworkUsageDescription': '读取你开启的监控共享服务。',
    'WatchAppGroup': '$(SSHMON_WATCH_GROUP)',
    'WatchKeychainGroup': '$(AppIdentifierPrefix)com.sshmon.watch.shared',
}, sort_keys=False))

# Checked-in entitlement baselines contain no team-specific identifiers.
# The actual signing inputs live under .build, so a local Team ID never edits
# tracked source files. Run this generator before opening a fresh Xcode project.
local = ROOT / 'Xcode' / 'Local.xcconfig'
local_text = local.read_text() if local.exists() else ''
def local_override(key):
    if key in os.environ:
        return True, os.environ[key].strip()
    for line in local_text.splitlines():
        line = line.partition('//')[0]
        match = re.fullmatch(r'\s*' + key + r'\s*=\s*(.*?)\s*', line)
        if match:
            return True, match.group(1).strip().strip('"')
    return False, ''

def local_setting(key):
    return local_override(key)[1]

def is_disabled_flag(raw):
    return raw.strip().upper() in ('NO', '0', 'FALSE', 'OFF')

embed_watch = local_setting('SSHMON_EMBED_WATCH').upper() in ('YES', '1', 'TRUE')
team, group = local_setting('DEVELOPMENT_TEAM'), local_setting('SSHMON_APP_GROUP')
if group and (not re.fullmatch(r'[A-Z0-9]{10}', team) or not group.startswith(team + '.') or '$' in group):
    raise SystemExit('macOS App Group 必须使用你的真实 Team ID 前缀；请配置 DEVELOPMENT_TEAM 和 SSHMON_APP_GROUP。')
if os.environ.get('CODE_SIGNING_ALLOWED') == 'YES' and not os.environ.get('IOS_DESTINATION') and not os.environ.get('WATCH_DESTINATION') and (not team or not group):
    raise SystemExit('签名小组件构建需要真实 DEVELOPMENT_TEAM 与 SSHMON_APP_GROUP；先配置 Xcode/Local.xcconfig。')
entitlement_directory = ROOT / '.build' / 'XcodeConfig'
entitlement_directory.mkdir(parents=True, exist_ok=True)
signing_xcconfig = entitlement_directory / 'Signing.xcconfig'
signing_lines = []
for name, sandbox in [('App', False), ('Widget', True)]:
    baseline = {'com.apple.security.app-sandbox': True} if sandbox else {}
    (ROOT / 'Xcode' / f'{name}.entitlements').write_bytes(plistlib.dumps(baseline))
    values = dict(baseline)
    if group:
        values['com.apple.security.application-groups'] = [group]
    (entitlement_directory / f'{name}.entitlements').write_bytes(plistlib.dumps(values))
if group:
    signing_lines.extend([
        'SSHMON_APP_ENTITLEMENTS = .build/XcodeConfig/App.entitlements',
        'SSHMON_WIDGET_ENTITLEMENTS = .build/XcodeConfig/Widget.entitlements',
    ])

ios_baseline = {
    'com.apple.security.application-groups': ['$(SSHMON_IOS_GROUP)'],
    'keychain-access-groups': ['$(AppIdentifierPrefix)com.sshmon.ios.shared'],
    'aps-environment': 'development',
    'com.apple.developer.usernotifications.time-sensitive': True,
}
ios_widget_baseline = {
    'com.apple.security.application-groups': ['$(SSHMON_IOS_GROUP)'],
    'keychain-access-groups': ['$(AppIdentifierPrefix)com.sshmon.ios.shared'],
}
(ROOT / 'Xcode' / 'IOS.entitlements').write_bytes(plistlib.dumps(ios_baseline))
(ROOT / 'Xcode' / 'IOSWidget.entitlements').write_bytes(plistlib.dumps(ios_widget_baseline))

has_ios_group, ios_group = local_override('SSHMON_IOS_GROUP')
has_ios_push, ios_push = local_override('SSHMON_IOS_PUSH')
has_ios_ts, ios_ts = local_override('SSHMON_IOS_TIME_SENSITIVE')
ios_group_empty = has_ios_group and not ios_group
ios_push_disabled = has_ios_push and is_disabled_flag(ios_push)
ios_ts_disabled = ios_push_disabled or (has_ios_ts and is_disabled_flag(ios_ts))
if ios_group_empty or ios_push_disabled or ios_ts_disabled:
    ios_override = {'keychain-access-groups': ['$(AppIdentifierPrefix)com.sshmon.ios.shared']}
    ios_widget_override = {'keychain-access-groups': ['$(AppIdentifierPrefix)com.sshmon.ios.shared']}
    if not ios_group_empty:
        ios_override['com.apple.security.application-groups'] = ['$(SSHMON_IOS_GROUP)']
        ios_widget_override['com.apple.security.application-groups'] = ['$(SSHMON_IOS_GROUP)']
    if not ios_push_disabled:
        ios_override['aps-environment'] = 'development'
        if not ios_ts_disabled:
            ios_override['com.apple.developer.usernotifications.time-sensitive'] = True
    (entitlement_directory / 'IOS.entitlements').write_bytes(plistlib.dumps(ios_override))
    (entitlement_directory / 'IOSWidget.entitlements').write_bytes(plistlib.dumps(ios_widget_override))
    signing_lines.extend([
        'SSHMON_IOS_ENTITLEMENTS = .build/XcodeConfig/IOS.entitlements',
        'SSHMON_IOS_WIDGET_ENTITLEMENTS = .build/XcodeConfig/IOSWidget.entitlements',
    ])

watch_baseline = {
    'com.apple.security.application-groups': ['$(SSHMON_WATCH_GROUP)'],
    'keychain-access-groups': ['$(AppIdentifierPrefix)com.sshmon.watch.shared'],
}
for name in ['Watch', 'WatchWidget']:
    (ROOT / 'Xcode' / f'{name}.entitlements').write_bytes(plistlib.dumps(watch_baseline))

has_watch_group, watch_group = local_override('SSHMON_WATCH_GROUP')
if has_watch_group and not watch_group:
    watch_override = {'keychain-access-groups': ['$(AppIdentifierPrefix)com.sshmon.watch.shared']}
    for name in ['Watch', 'WatchWidget']:
        (entitlement_directory / f'{name}.entitlements').write_bytes(plistlib.dumps(watch_override))
    signing_lines.extend([
        'SSHMON_WATCH_ENTITLEMENTS = .build/XcodeConfig/Watch.entitlements',
        'SSHMON_WATCH_WIDGET_ENTITLEMENTS = .build/XcodeConfig/WatchWidget.entitlements',
    ])

if signing_lines:
    signing_xcconfig.write_text('// Generated local entitlement overrides (gitignored).\n' + '\n'.join(signing_lines) + '\n')
elif signing_xcconfig.exists():
    signing_xcconfig.unlink()

ios_shared_core_files = [
    'Models.swift',
    'SSHModels.swift',
    'LinuxMetrics.swift',
    'LinuxCollectorScript.swift',
    'DarwinCollectorScript.swift',
    'LinuxFrameDecoder.swift',
    'LinuxMetricsProcessor.swift',
    'HostTrust.swift',
    'MeshModels.swift',
]

specs = [
    ('SSHMonApp', 'Sources/SSHMonApp', 'SSH Mon.app', 'wrapper.application', 'com.apple.product-type.application', ['SSHMonCore', 'SSHMonShared', 'SSHMonPersistence', 'SwiftTerm']),
    ('SSHMonAskpass', 'Sources/SSHMonAskpass', 'SSHMonAskpass', 'compiled.mach-o.executable', 'com.apple.product-type.tool', ['SSHMonCore']),
    ('SSHMonWidget', 'Sources/SSHMonWidget', 'SSHMonWidget.appex', 'wrapper.app-extension', 'com.apple.product-type.app-extension', ['SSHMonShared']),
    ('SSHMonIOS', 'iOS/SSHMonIOS', 'SSHMonIOS.app', 'wrapper.application', 'com.apple.product-type.application', ['SSHMonShared', 'SSHMonPersistence', 'SwiftTerm']),
    ('SSHMonIOSWidget', 'iOS/SSHMonIOSWidget', 'SSHMonIOSWidget.appex', 'wrapper.app-extension', 'com.apple.product-type.app-extension', ['SSHMonShared']),
    ('SSHMonWatch', 'Watch/SSHMonWatch', 'SSHMonWatch.app', 'wrapper.application', 'com.apple.product-type.application', ['SSHMonShared']),
    ('SSHMonWatchWidget', 'Watch/SSHMonWatchWidget', 'SSHMonWatchWidget.appex', 'wrapper.app-extension', 'com.apple.product-type.app-extension', ['SSHMonShared']),
]
targets = []
source_references = {}
for name, source_path, product, file_type, product_type, libraries in specs:
    sources = []
    paths = list((ROOT / source_path).rglob('*.swift')) if name == 'SSHMonIOS' else list((ROOT / source_path).glob('*.swift'))
    if name in ('SSHMonWatch', 'SSHMonWatchWidget'):
        paths += list((ROOT / 'Watch' / 'Shared').glob('*.swift'))
    if name in ('SSHMonIOS', 'SSHMonIOSWidget'):
        paths += list((ROOT / 'iOS' / 'Shared').glob('*.swift'))
    if name == 'SSHMonIOS':
        for core_file in ios_shared_core_files:
            candidate = ROOT / 'Sources' / 'SSHMonCore' / core_file
            if candidate.exists():
                paths.append(candidate)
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
    phases = []
    if name == 'SSHMonIOS':
        mobile_go_script = '''set -euo pipefail
if [[ "${ACTION:-build}" == "installhdrs" || "${ACTION:-build}" == "clean" ]]; then
  exit 0
fi
mkdir -p "$DERIVED_FILE_DIR/go-slices"
export PATH="/opt/homebrew/bin:/usr/local/go/bin:/usr/local/bin:/opt/local/bin:$HOME/go/bin:$HOME/.local/bin:$HOME/.asdf/shims:$HOME/.local/share/mise/shims:$PATH"
for sdk_bin in "$HOME"/sdk/go*/bin "$HOME"/go/sdk/go*/bin /opt/homebrew/opt/go/libexec/bin /usr/local/opt/go/libexec/bin; do
  if [[ -d "$sdk_bin" ]]; then export PATH="$sdk_bin:$PATH"; fi
done

common_git_dir="$(git -C "$SRCROOT" rev-parse --git-common-dir 2>/dev/null || echo "")"
main_repo_root=""
if [[ -n "$common_git_dir" ]]; then
  main_repo_root="$(cd "$SRCROOT" && cd "$common_git_dir/.." 2>/dev/null && pwd || echo "")"
fi

try_prebuilt_xcframework() {
  local xcfw_slice="ios-arm64"
  if [[ "${PLATFORM_NAME:-}" == *simulator* ]]; then
    xcfw_slice="ios-arm64_x86_64-simulator"
  fi
  local candidates=(
    "$SRCROOT/.build/SSHMonMobileCore.xcframework/$xcfw_slice/libSSHMonMobileCore.a"
    "$SRCROOT/Vendor/SSHMonMobileCore.xcframework/$xcfw_slice/libSSHMonMobileCore.a"
    "$SRCROOT/iOS/SSHMonMobileCore.xcframework/$xcfw_slice/libSSHMonMobileCore.a"
  )
  if [[ -n "$main_repo_root" ]]; then
    candidates+=("$main_repo_root/.build/SSHMonMobileCore.xcframework/$xcfw_slice/libSSHMonMobileCore.a")
  fi
  for cand in "${candidates[@]}"; do
    if [[ -f "$cand" ]]; then
      echo "note: Using prebuilt SSHMonMobileCore archive: $cand"
      cp -f "$cand" "$DERIVED_FILE_DIR/libSSHMonMobileCore.a"
      return 0
    fi
  done
  return 1
}

if [[ "${SSHMON_USE_PREBUILT_MOBILE_CORE:-0}" == "1" ]]; then
  if try_prebuilt_xcframework; then exit 0; fi
fi

if ! command -v go >/dev/null 2>&1; then
  if try_prebuilt_xcframework; then exit 0; fi
  echo "error: 未检测到 Go 编译环境（需 Go 1.24+）。请先在终端执行 'brew install go' 后重新编译，或在已安装 Go 的机器运行 './scripts/build-mobile-xcframework.sh' 并将 .build/SSHMonMobileCore.xcframework 复制到本工程目录下。" >&2
  exit 1
fi

if [[ -d "$SRCROOT/.build/gocache" ]] && [[ -w "$SRCROOT/.build/gocache" ]]; then
  export GOCACHE="$SRCROOT/.build/gocache"
else
  export GOCACHE="${OBJROOT:-$DERIVED_FILE_DIR}/go-cache"
  mkdir -p "$GOCACHE"
fi

if [[ -d "$SRCROOT/.build/gopath/pkg/mod" ]]; then
  export GOTOOLCHAIN="${GOTOOLCHAIN:-local}"
  export GOSUMDB="${GOSUMDB:-off}"
  export GOPATH="$SRCROOT/.build/gopath"
  export GOMODCACHE="$SRCROOT/.build/gopath/pkg/mod"
elif [[ -n "$main_repo_root" && -d "$main_repo_root/.build/gopath/pkg/mod" ]]; then
  export GOTOOLCHAIN="${GOTOOLCHAIN:-local}"
  export GOSUMDB="${GOSUMDB:-off}"
  export GOPATH="$main_repo_root/.build/gopath"
  export GOMODCACHE="$main_repo_root/.build/gopath/pkg/mod"
else
  export GOPROXY="${GOPROXY:-https://proxy.golang.org|https://goproxy.cn|https://mirrors.aliyun.com/goproxy/|direct}"
fi

clang_bin="$(xcrun --sdk "$PLATFORM_NAME" --find clang)"
min_ios="${IPHONEOS_DEPLOYMENT_TARGET:-17.0}"
if [[ "$PLATFORM_NAME" == *simulator* ]]; then
  min_flag="-mios-simulator-version-min=$min_ios"
else
  min_flag="-miphoneos-version-min=$min_ios"
fi

slice_libs=()
for arch in ${ARCHS:-arm64}; do
  case "$arch" in
    arm64) goarch="arm64" ;;
    x86_64) goarch="amd64" ;;
    *)
      echo "warning: Skipping unsupported Go iOS architecture '$arch'" >&2
      continue
      ;;
  esac
  out_slice="$DERIVED_FILE_DIR/go-slices/libSSHMonMobileCore-${arch}.a"
  cc_wrap="$DERIVED_FILE_DIR/go-slices/cc-${arch}.sh"
  cat > "$cc_wrap" <<EOF
#!/bin/sh
exec "$clang_bin" -isysroot "$SDKROOT" "$min_flag" -arch "$arch" "\$@"
EOF
  chmod +x "$cc_wrap"
  build_log="$DERIVED_FILE_DIR/go-slices/go-build-${arch}.log"
  if ! (
    cd "$SRCROOT/mesh"
    CGO_ENABLED=1 GOOS=ios GOARCH="$goarch" SDKROOT="$SDKROOT" \
      CC="$cc_wrap" CGO_CFLAGS="" CGO_LDFLAGS="" \
      go build -trimpath -buildmode=c-archive -o "$out_slice" ./mobile/cbridge
  ) >"$build_log" 2>&1; then
    cat "$build_log" >&2
    if try_prebuilt_xcframework; then exit 0; fi
    last_err="$(tail -n 3 "$build_log" | tr '\n' ' ')"
    echo "error: Build Go SSHMonMobileCore (${arch}) 编译失败: ${last_err}" >&2
    exit 1
  fi
  slice_libs+=("$out_slice")
done

if [[ "${#slice_libs[@]}" -eq 0 ]]; then
  if try_prebuilt_xcframework; then exit 0; fi
  echo "error: Build Go SSHMonMobileCore 未生成任何有效架构切片 (ARCHS=${ARCHS:-empty})。" >&2
  exit 1
elif [[ "${#slice_libs[@]}" -eq 1 ]]; then
  cp -f "${slice_libs[0]}" "$DERIVED_FILE_DIR/libSSHMonMobileCore.a"
else
  lipo -create "${slice_libs[@]}" -output "$DERIVED_FILE_DIR/libSSHMonMobileCore.a"
fi
'''
        phases.append(obj('script:SSHMonMobileCore', 'PBXShellScriptBuildPhase', f'alwaysOutOfDate = 1; buildActionMask = 2147483647; files = (); inputFileListPaths = (); inputPaths = (); name = "Build Go SSHMonMobileCore"; outputFileListPaths = (); outputPaths = ("$(DERIVED_FILE_DIR)/libSSHMonMobileCore.a",); runOnlyForDeploymentPostprocessing = 0; shellPath = /bin/bash; shellScript = {q(mobile_go_script)};'))
    phases.extend([source_phase, framework_phase])
    native_dependencies = []
    if name == 'SSHMonApp':
        if (ROOT / 'Xcode' / 'AppIcon.icns').exists():
            icon_ref = obj('file:Xcode/AppIcon.icns', 'PBXFileReference', 'lastKnownFileType = image.icns; path = Xcode/AppIcon.icns; sourceTree = SOURCE_ROOT;')
            file_refs.append(icon_ref)
            icon_build = obj('build:SSHMonApp:AppIcon.icns', 'PBXBuildFile', f'fileRef = {icon_ref};')
            phases.append(obj('resources:SSHMonApp', 'PBXResourcesBuildPhase', f'buildActionMask = 2147483647; files = ({icon_build},); runOnlyForDeploymentPostprocessing = 0;'))
        for child, destination, subfolder in [('SSHMonAskpass', 'Contents/Helpers', '1'), ('SSHMonWidget', '', '13')]:
            proxy = obj('proxy:' + child, 'PBXContainerItemProxy', f'containerPortal = {project_id}; proxyType = 1; remoteGlobalIDString = {uid("target:" + child)}; remoteInfo = {child};')
            native_dependencies.append(obj('dependency:' + child, 'PBXTargetDependency', f'target = {uid("target:" + child)}; targetProxy = {proxy};'))
            embed = obj('embed:' + child, 'PBXBuildFile', f'fileRef = {uid("product:" + child)}; settings = {{ ATTRIBUTES = (CodeSignOnCopy, RemoveHeadersOnCopy,); }};')
            phases.append(obj('copy:' + child, 'PBXCopyFilesBuildPhase', f'buildActionMask = 2147483647; dstPath = {q(destination)}; dstSubfolderSpec = {subfolder}; files = ({embed},); name = {q("Embed " + child)}; runOnlyForDeploymentPostprocessing = 0;'))
        netd_script = r'''set -euo pipefail
if [[ "${ACTION:-build}" == "installhdrs" || "${ACTION:-build}" == "clean" ]]; then
  exit 0
fi
export PATH="/opt/homebrew/bin:/usr/local/go/bin:/usr/local/bin:/opt/local/bin:$HOME/go/bin:$HOME/.local/bin:$HOME/.asdf/shims:$HOME/.local/share/mise/shims:$PATH"
for sdk_bin in "$HOME"/sdk/go*/bin "$HOME"/go/sdk/go*/bin /opt/homebrew/opt/go/libexec/bin /usr/local/opt/go/libexec/bin; do
  if [[ -d "$sdk_bin" ]]; then export PATH="$sdk_bin:$PATH"; fi
done
if [[ -f "$SRCROOT/mesh/netd/cmd/sshmon-netd/main.go" ]]; then
  helper_dir="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
  mkdir -p "$helper_dir"
  if ! command -v go >/dev/null 2>&1; then
    if [[ -x "$SRCROOT/build/sshmon-netd" ]]; then
      cp -f "$SRCROOT/build/sshmon-netd" "$helper_dir/sshmon-netd"
    else
      echo "error: 未检测到 Go 编译环境（需 Go 1.24+），请先执行 'brew install go' 后重新编译。" >&2
      exit 1
    fi
  else
    if [[ -d "$SRCROOT/.build/gocache" ]] && [[ -w "$SRCROOT/.build/gocache" ]]; then
      export GOCACHE="$SRCROOT/.build/gocache"
    else
      export GOCACHE="${OBJROOT:-$DERIVED_FILE_DIR}/go-cache"
      mkdir -p "$GOCACHE"
    fi
    common_git_dir="$(git -C "$SRCROOT" rev-parse --git-common-dir 2>/dev/null || echo "")"
    main_repo_root=""
    if [[ -n "$common_git_dir" ]]; then
      main_repo_root="$(cd "$SRCROOT" && cd "$common_git_dir/.." 2>/dev/null && pwd || echo "")"
    fi
    if [[ -d "$SRCROOT/.build/gopath/pkg/mod" ]]; then
      export GOTOOLCHAIN="${GOTOOLCHAIN:-local}"
      export GOSUMDB="${GOSUMDB:-off}"
      export GOPATH="$SRCROOT/.build/gopath"
      export GOMODCACHE="$SRCROOT/.build/gopath/pkg/mod"
    elif [[ -n "$main_repo_root" && -d "$main_repo_root/.build/gopath/pkg/mod" ]]; then
      export GOTOOLCHAIN="${GOTOOLCHAIN:-local}"
      export GOSUMDB="${GOSUMDB:-off}"
      export GOPATH="$main_repo_root/.build/gopath"
      export GOMODCACHE="$main_repo_root/.build/gopath/pkg/mod"
    else
      export GOPROXY="${GOPROXY:-https://proxy.golang.org|https://goproxy.cn|https://mirrors.aliyun.com/goproxy/|direct}"
    fi
    clang_bin="$(xcrun --sdk "${PLATFORM_NAME:-macosx}" --find clang 2>/dev/null || command -v clang)"
    min_mac="${MACOSX_DEPLOYMENT_TARGET:-15.0}"
    slice_dir="${DERIVED_FILE_DIR:-$SRCROOT/.build}/netd-slices"
    mkdir -p "$slice_dir"
    slice_bins=()
    for arch in ${ARCHS:-$(uname -m)}; do
      case "$arch" in
        arm64) goarch="arm64" ;;
        x86_64) goarch="amd64" ;;
        *)
          echo "warning: Skipping unsupported Go macOS architecture '$arch'" >&2
          continue
          ;;
      esac
      cc_wrap="$slice_dir/cc-${arch}.sh"
      if [[ -n "${SDKROOT:-}" && -d "${SDKROOT:-}" ]]; then
        cat > "$cc_wrap" <<EOF
#!/bin/sh
exec "$clang_bin" -isysroot "$SDKROOT" "-mmacosx-version-min=$min_mac" -arch "$arch" "\$@"
EOF
      else
        cat > "$cc_wrap" <<EOF
#!/bin/sh
exec "$clang_bin" "-mmacosx-version-min=$min_mac" -arch "$arch" "\$@"
EOF
      fi
      chmod +x "$cc_wrap"
      out_slice="$slice_dir/sshmon-netd-${arch}"
      (
        cd "$SRCROOT/mesh"
        CGO_ENABLED=1 GOOS=darwin GOARCH="$goarch" CC="$cc_wrap" \
          go build -trimpath -o "$out_slice" ./netd/cmd/sshmon-netd
      )
      slice_bins+=("$out_slice")
    done
    if [[ "${#slice_bins[@]}" -eq 0 ]]; then
      echo "error: sshmon-netd 未生成任何有效架构切片 (ARCHS=${ARCHS:-empty})" >&2
      exit 1
    elif [[ "${#slice_bins[@]}" -eq 1 ]]; then
      cp -f "${slice_bins[0]}" "$helper_dir/sshmon-netd"
    else
      /usr/bin/lipo -create "${slice_bins[@]}" -output "$helper_dir/sshmon-netd"
    fi
  fi
  if [[ "${CODE_SIGNING_ALLOWED:-YES}" != "NO" ]]; then
    sign_id="${EXPANDED_CODE_SIGN_IDENTITY:--}"
    /usr/bin/codesign --force --sign "$sign_id" --identifier com.sshmon.mac.netd --timestamp=none "$helper_dir/sshmon-netd"
  fi
fi
'''
        phases.append(obj('script:SSHMonNetd', 'PBXShellScriptBuildPhase', f'alwaysOutOfDate = 1; buildActionMask = 2147483647; files = (); inputFileListPaths = (); inputPaths = (); name = "Build and Embed sshmon-netd"; outputFileListPaths = (); outputPaths = (); runOnlyForDeploymentPostprocessing = 0; shellPath = /bin/bash; shellScript = {q(netd_script)};'))
    if name == 'SSHMonIOS':
        child = 'SSHMonIOSWidget'
        proxy = obj('proxy:' + child, 'PBXContainerItemProxy', f'containerPortal = {project_id}; proxyType = 1; remoteGlobalIDString = {uid("target:" + child)}; remoteInfo = {child};')
        native_dependencies.append(obj('dependency:' + child, 'PBXTargetDependency', f'target = {uid("target:" + child)}; targetProxy = {proxy};'))
        embed = obj('embed:' + child, 'PBXBuildFile', f'fileRef = {uid("product:" + child)}; settings = {{ ATTRIBUTES = (CodeSignOnCopy, RemoveHeadersOnCopy,); }};')
        phases.append(obj('copy:' + child, 'PBXCopyFilesBuildPhase', f'buildActionMask = 2147483647; dstPath = ""; dstSubfolderSpec = 13; files = ({embed},); name = "Embed iOS Widgets"; runOnlyForDeploymentPostprocessing = 0;'))
        if embed_watch:
            watch_child = 'SSHMonWatch'
            watch_proxy = obj('proxy:ios:' + watch_child, 'PBXContainerItemProxy', f'containerPortal = {project_id}; proxyType = 1; remoteGlobalIDString = {uid("target:" + watch_child)}; remoteInfo = {watch_child};')
            native_dependencies.append(obj('dependency:ios:' + watch_child, 'PBXTargetDependency', f'target = {uid("target:" + watch_child)}; targetProxy = {watch_proxy};'))
            watch_embed = obj('embed:ios:' + watch_child, 'PBXBuildFile', f'fileRef = {uid("product:" + watch_child)}; settings = {{ ATTRIBUTES = (RemoveHeadersOnCopy,); }};')
            phases.append(obj('copy:ios:' + watch_child, 'PBXCopyFilesBuildPhase', f'buildActionMask = 2147483647; dstPath = "$(CONTENTS_FOLDER_PATH)/Watch"; dstSubfolderSpec = 16; files = ({watch_embed},); name = "Embed Watch Content"; runOnlyForDeploymentPostprocessing = 0;'))
    if name == 'SSHMonWatch':
        child = 'SSHMonWatchWidget'
        proxy = obj('proxy:' + child, 'PBXContainerItemProxy', f'containerPortal = {project_id}; proxyType = 1; remoteGlobalIDString = {uid("target:" + child)}; remoteInfo = {child};')
        native_dependencies.append(obj('dependency:' + child, 'PBXTargetDependency', f'target = {uid("target:" + child)}; targetProxy = {proxy};'))
        embed = obj('embed:' + child, 'PBXBuildFile', f'fileRef = {uid("product:" + child)}; settings = {{ ATTRIBUTES = (CodeSignOnCopy, RemoveHeadersOnCopy,); }};')
        phases.append(obj('copy:' + child, 'PBXCopyFilesBuildPhase', f'buildActionMask = 2147483647; dstPath = ""; dstSubfolderSpec = 13; files = ({embed},); name = "Embed Watch Widgets"; runOnlyForDeploymentPostprocessing = 0;'))
    bundle_ids = {
        'SSHMonApp': 'com.sshmon.mac',
        'SSHMonAskpass': 'com.sshmon.mac.askpass',
        'SSHMonWidget': 'com.sshmon.mac.widgets',
        'SSHMonIOS': '$(SSHMON_IOS_BUNDLE_ID)',
        'SSHMonIOSWidget': '$(SSHMON_IOS_BUNDLE_ID).widgets',
        # watchOS requires the watch app ID to be prefixed by its companion
        # (WKCompanionAppBundleIdentifier) ID, and the widget by the watch app ID.
        'SSHMonWatch': '$(SSHMON_WATCH_BUNDLE_ID)',
        'SSHMonWatchWidget': '$(SSHMON_WATCH_BUNDLE_ID).widgets',
    }
    base = {'PRODUCT_NAME': 'SSH Mon' if name == 'SSHMonApp' else name,
            'PRODUCT_BUNDLE_IDENTIFIER': bundle_ids[name],
            'SWIFT_STRICT_CONCURRENCY': 'complete', 'ALWAYS_SEARCH_USER_PATHS': 'NO', 'ENABLE_HARDENED_RUNTIME': 'YES', 'ENABLE_USER_SCRIPT_SANDBOXING': 'NO', 'SDKROOT': 'macosx',
            'OTHER_SWIFT_FLAGS': ['-disable-sandbox'],
            'SKIP_INSTALL': 'NO' if name == 'SSHMonApp' else 'YES'}
    if name == 'SSHMonApp':
        base.update({'INFOPLIST_FILE': 'Xcode/App-Info.plist', 'EXECUTABLE_NAME': 'SSHMonApp', 'ENABLE_APP_SANDBOX': 'NO', 'CODE_SIGN_ENTITLEMENTS': '$(SSHMON_APP_ENTITLEMENTS)'})
    elif name == 'SSHMonWidget':
        base.update({'INFOPLIST_FILE': 'Xcode/Widget-Info.plist', 'ENABLE_APP_SANDBOX': 'YES', 'CODE_SIGN_ENTITLEMENTS': '$(SSHMON_WIDGET_ENTITLEMENTS)', 'APPLICATION_EXTENSION_API_ONLY': 'YES', 'SWIFT_EMIT_LOC_STRINGS': 'YES'})
    elif name in ('SSHMonIOS', 'SSHMonIOSWidget'):
        ios_kind = 'IOS' if name == 'SSHMonIOS' else 'IOSWidget'
        ios_entitlements = '$(SSHMON_IOS_ENTITLEMENTS)' if ios_kind == 'IOS' else '$(SSHMON_IOS_WIDGET_ENTITLEMENTS)'
        base.update({
            'INFOPLIST_FILE': f'Xcode/{ios_kind}-Info.plist',
            'SDKROOT': 'iphoneos',
            'IPHONEOS_DEPLOYMENT_TARGET': '17.0',
            'SUPPORTED_PLATFORMS': 'iphoneos iphonesimulator',
            'TARGETED_DEVICE_FAMILY': '1,2',
            'SKIP_INSTALL': 'NO' if ios_kind == 'IOS' else 'YES',
            'ENABLE_HARDENED_RUNTIME': 'NO',
            'CODE_SIGN_ENTITLEMENTS': ios_entitlements,
            'SWIFT_EMIT_LOC_STRINGS': 'YES',
            'OTHER_SWIFT_FLAGS': ['-disable-sandbox'],
        })
        if ios_kind == 'IOS':
            base['SWIFT_INCLUDE_PATHS'] = ['$(SRCROOT)/iOS/Shared/SSHMonMobileCore']
            base['HEADER_SEARCH_PATHS'] = ['$(SRCROOT)/iOS/Shared/SSHMonMobileCore']
            base['OTHER_LDFLAGS'] = ['-force_load', '$(DERIVED_FILE_DIR)/libSSHMonMobileCore.a', '-lresolv', '-lsqlite3', '-framework', 'CoreFoundation', '-framework', 'Security']
        else:
            base['APPLICATION_EXTENSION_API_ONLY'] = 'YES'
    elif name in ('SSHMonWatch', 'SSHMonWatchWidget'):
        watch_kind = 'Watch' if name == 'SSHMonWatch' else 'WatchWidget'
        watch_entitlements = '$(SSHMON_WATCH_ENTITLEMENTS)' if watch_kind == 'Watch' else '$(SSHMON_WATCH_WIDGET_ENTITLEMENTS)'
        watch_skip_install = ('YES' if embed_watch else 'NO') if watch_kind == 'Watch' else 'YES'
        base.update({'INFOPLIST_FILE': f'Xcode/{watch_kind}-Info.plist', 'SDKROOT': 'watchos',
                     'WATCHOS_DEPLOYMENT_TARGET': '10.0', 'SUPPORTED_PLATFORMS': 'watchos watchsimulator',
                     'TARGETED_DEVICE_FAMILY': '4', 'SKIP_INSTALL': watch_skip_install, 'ENABLE_HARDENED_RUNTIME': 'NO',
                     'CODE_SIGN_ENTITLEMENTS': watch_entitlements,
                     'SWIFT_EMIT_LOC_STRINGS': 'YES'})
        if watch_kind == 'WatchWidget':
            base['APPLICATION_EXTENSION_API_ONLY'] = 'YES'
    else:
        base.update({'CREATE_INFOPLIST_SECTION_IN_BINARY': 'YES', 'GENERATE_INFOPLIST_FILE': 'YES'})
    configurations = []
    for configuration in ['Debug', 'Release']:
        values = dict(base)
        values.update({'SWIFT_OPTIMIZATION_LEVEL': '-Onone' if configuration == 'Debug' else '-O', 'DEBUG_INFORMATION_FORMAT': 'dwarf' if configuration == 'Debug' else 'dwarf-with-dsym', 'ONLY_ACTIVE_ARCH': 'YES' if configuration == 'Debug' else 'NO'})
        if configuration == 'Debug':
            values['SWIFT_ACTIVE_COMPILATION_CONDITIONS'] = 'DEBUG'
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
(scheme_directory / 'SSHMon.xcscheme').write_text(f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion="2600" version="1.3">
  <BuildAction parallelizeBuildables="YES" buildImplicitDependencies="YES"><BuildActionEntries><BuildActionEntry buildForTesting="YES" buildForRunning="YES" buildForArchiving="YES" buildForAnalyzing="YES" buildForProfiling="YES"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{uid('target:SSHMonApp')}" BuildableName="SSH Mon.app" BlueprintName="SSHMonApp" ReferencedContainer="container:SSHMon.xcodeproj"/></BuildActionEntry></BuildActionEntries></BuildAction>
  <LaunchAction buildConfiguration="Debug" selectedDebuggerIdentifier="Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier="Xcode.IDEFoundation.Launcher.LLDB" launchStyle="0" useCustomWorkingDirectory="NO" ignoresPersistentStateOnLaunch="NO" debugDocumentVersioning="YES" debugServiceExtension="internal" allowLocationSimulation="NO"><BuildableProductRunnable runnableDebuggingMode="0"><BuildableReference BuildableIdentifier="primary" BlueprintIdentifier="{uid('target:SSHMonApp')}" BuildableName="SSH Mon.app" BlueprintName="SSHMonApp" ReferencedContainer="container:SSHMon.xcodeproj"/></BuildableProductRunnable></LaunchAction>
  <ProfileAction buildConfiguration="Release" shouldUseLaunchSchemeArgsEnv="YES" savedToolIdentifier="" useCustomWorkingDirectory="NO" debugDocumentVersioning="YES"/>
  <AnalyzeAction buildConfiguration="Debug"/>
  <ArchiveAction buildConfiguration="Release" revealArchiveInOrganizer="YES"/>
</Scheme>
''')
print(PROJECT)

mac_scheme = (scheme_directory / 'SSHMon.xcscheme').read_text()

ios_scheme = mac_scheme.replace(uid('target:SSHMonApp'), uid('target:SSHMonIOS'))
ios_scheme = ios_scheme.replace('SSH Mon.app', 'SSHMonIOS.app').replace('BlueprintName="SSHMonApp"', 'BlueprintName="SSHMonIOS"')
(scheme_directory / 'SSHMonIOS.xcscheme').write_text(ios_scheme)

watch_scheme = mac_scheme.replace(uid('target:SSHMonApp'), uid('target:SSHMonWatch'))
watch_scheme = watch_scheme.replace('SSH Mon.app', 'SSHMonWatch.app').replace('BlueprintName="SSHMonApp"', 'BlueprintName="SSHMonWatch"')
(scheme_directory / 'SSHMonWatch.xcscheme').write_text(watch_scheme)
