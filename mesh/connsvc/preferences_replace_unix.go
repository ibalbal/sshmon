//go:build !windows

package connsvc

import "os"

func replacePreferencePath(from, to string) error {
	return os.Rename(from, to)
}
