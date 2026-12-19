package localsubs

import (
	"errors"
	"io"
	"os"
	"syscall"
)

var errUnstableConfig = errors.New("configuration is not a stable bounded file")

// Dotfiles may be symlinks. Verify their resolved identity again after reading,
// and bound the descriptor itself even if a tool rewrites it during a scan.
func readStableFile(path string, limit int64) ([]byte, os.FileInfo, error) {
	before, err := os.Stat(path)
	if err != nil {
		return nil, nil, err
	}
	if !before.Mode().IsRegular() || before.Size() <= 0 || before.Size() > limit {
		return nil, nil, errUnstableConfig
	}
	matches := func(info os.FileInfo, err error) bool {
		return err == nil && info.Mode().IsRegular() && os.SameFile(before, info) &&
			before.Size() == info.Size() && before.ModTime().Equal(info.ModTime())
	}
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, nil, err
	}
	defer file.Close()
	if !matches(file.Stat()) {
		return nil, nil, errUnstableConfig
	}
	raw, err := io.ReadAll(io.LimitReader(file, limit+1))
	if err != nil {
		return nil, nil, err
	}
	if int64(len(raw)) != before.Size() || !matches(file.Stat()) || !matches(os.Stat(path)) {
		return nil, nil, errUnstableConfig
	}
	return raw, before, nil
}

func readLocalConfig(path string) ([]byte, error) {
	raw, _, err := readStableFile(path, maxConfigFileBytes)
	return raw, err
}
