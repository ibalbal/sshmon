import SSHMonShared
import Foundation

/// Choose on the remote host, rather than inferring its OS from an address.
public enum RemoteCollectorScript {
    public static func preferDarwinNetd(in defaults: AirTTYPreferences) -> Bool {
        defaults.object(forKey: DarwinCollectorScript.preferNetdDefaultsKey) as? Bool ?? true
    }
    public static func basic(preferDarwinNetd: Bool) -> String {
        dispatch(linux: LinuxCollectorScript.basic, darwin: DarwinCollectorScript.remoteBasic(preferNetd: preferDarwinNetd))
    }
    public static func slow(preferDarwinNetd: Bool) -> String {
        dispatch(linux: LinuxCollectorScript.slow, darwin: DarwinCollectorScript.remoteSlow(preferNetd: preferDarwinNetd))
    }
    private static func dispatch(linux: String, darwin: String) -> String {
        "case $(uname -s) in\nDarwin)\n" + darwin + "\n;;\nLinux)\n" + linux + "\n;;\n*) printf '%s\\n' 'Unsupported monitoring OS' >&2; exit 65;;\nesac\n"
    }
}
