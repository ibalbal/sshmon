#!/bin/bash
set -e
mkdir -p .build/home
p=Packages/SSHMonKit/.build/debug
export CLANG_MODULE_CACHE_PATH="$PWD/.build/modcache"
dev="$(xcode-select -p)/Platforms/MacOSX.platform/Developer"
flags=(-Xfrontend -disable-sandbox -swift-version 6 -target arm64-apple-macosx15.0 -I "$p/Modules" -D DEBUG -enable-testing -parse-as-library)
rg --files App/macOS App/Shared/{ConnectionPrompts,InProcess,Route} -g '*.swift' |sort > .build/files
python3 - <<'PY'
import json
d={s.strip():{'object':'.build/'+s.strip().split('/')[-1]+'.o','swift-dependencies':'.build/'+s.strip().split('/')[-1]+'.swiftdeps'} for s in open('.build/files')}
d['']={'swift-dependencies':'.build/master.swiftdeps'}
json.dump(d, open('.build/map','w'))
PY
swiftc "${flags[@]}" -module-name SSHMonApp -j 8 -enable-batch-mode -incremental -output-file-map .build/map -emit-module -emit-module-path .build/SSHMonApp.swiftmodule -emit-library -o .build/libSSHMonApp.dylib -Xlinker -undefined -Xlinker dynamic_lookup @.build/files "$p"/{SSHMonShared,SSHMonPersistence,SwiftTerm,SSHMonCore,SSHMonSSHMac,SSHMonTestSupport}.build/*.o -lsqlite3
mkdir -p .build/Mac.xctest/Contents/MacOS
swiftc "${flags[@]}" -module-name SSHMonAppTests -I .build -F "$dev/Library/Frameworks" -I "$dev/usr/lib" -L "$dev/usr/lib" -L .build -lSSHMonApp -whole-module-optimization -Xlinker -bundle -o .build/Mac.xctest/Contents/MacOS/Mac $(rg --files App/Tests/SSHMonAppTests -g '*.swift')
