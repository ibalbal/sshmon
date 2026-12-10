package winshell

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// Resolve probes pwsh.exe -> powershell.exe -> cmd.exe (COMSPEC).
func Resolve() (exePath string, cmdLine string) {
	if p, err := exec.LookPath("pwsh.exe"); err == nil && p != "" {
		return p, fmt.Sprintf(`"%s" -NoLogo`, p)
	}
	if pf := strings.TrimSpace(os.Getenv("ProgramFiles")); pf != "" {
		for _, sub := range []string{
			filepath.Join(pf, "PowerShell", "7", "pwsh.exe"),
			filepath.Join(pf, "PowerShell", "7-preview", "pwsh.exe"),
		} {
			if st, err := os.Stat(sub); err == nil && !st.IsDir() {
				return sub, fmt.Sprintf(`"%s" -NoLogo`, sub)
			}
		}
	}
	if p, err := exec.LookPath("powershell.exe"); err == nil && p != "" {
		return p, fmt.Sprintf(`"%s" -NoLogo`, p)
	}
	if comspec := strings.TrimSpace(os.Getenv("COMSPEC")); comspec != "" {
		if st, err := os.Stat(comspec); err == nil && !st.IsDir() {
			return comspec, fmt.Sprintf(`"%s"`, comspec)
		}
	}
	if p, err := exec.LookPath("cmd.exe"); err == nil && p != "" {
		return p, fmt.Sprintf(`"%s"`, p)
	}
	return `C:\Windows\System32\cmd.exe`, `"C:\Windows\System32\cmd.exe"`
}
