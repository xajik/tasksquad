// Package update finds, verifies and installs newer tsq releases from GitHub.
//
// Every install follows the same steps: find the newest v* release that has the
// file this install needs, download it, compare its SHA-256 with the release's
// checksum file, check that it really is the expected version, and only then
// replace the installed copy by renaming, putting the old one back on failure.
package update

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// DefaultFeed lists releases newest first. It is the whole list rather than
// releases/latest because the newest release can lack the macOS app.
const DefaultFeed = "https://api.github.com/repos/xajik/tasksquad/releases?per_page=50"

// ErrDevBuild is returned for builds without a release version.
var ErrDevBuild = errors.New("this is a development build without a release version, so it can't be updated")

// stableTag matches this daemon's releases; macos-v* tags are the native app's.
var stableTag = regexp.MustCompile(`^v?(\d+)\.(\d+)\.(\d+)$`)

// Release is a published version that can replace the installed one.
type Release struct {
	Version string // without the leading "v"
	PageURL string
	assets  map[string]string // file name → download URL
}

type feedRelease struct {
	Tag        string `json:"tag_name"`
	Draft      bool   `json:"draft"`
	Prerelease bool   `json:"prerelease"`
	PageURL    string `json:"html_url"`
	Assets     []struct {
		Name string `json:"name"`
		URL  string `json:"browser_download_url"`
	} `json:"assets"`
}

func parseVersion(s string) (v [3]int, ok bool) {
	m := stableTag.FindStringSubmatch(s)
	if m == nil {
		return v, false
	}
	for i := range v {
		n, err := strconv.Atoi(m[i+1])
		if err != nil {
			return v, false
		}
		v[i] = n
	}
	return v, true
}

func newer(a, b [3]int) bool {
	for i := range a {
		if a[i] != b[i] {
			return a[i] > b[i]
		}
	}
	return false
}

// newestRelease picks the highest version above current that has every file in
// needed(version). It returns nil when there is none.
func newestRelease(feed []feedRelease, current string, needed func(version string) []string) (*Release, error) {
	best, ok := parseVersion(current)
	if !ok {
		return nil, ErrDevBuild
	}
	var found *Release
next:
	for _, r := range feed {
		v, ok := parseVersion(r.Tag)
		if !ok || !strings.HasPrefix(r.Tag, "v") || r.Draft || r.Prerelease || !newer(v, best) {
			continue
		}
		assets := map[string]string{}
		for _, a := range r.Assets {
			assets[a.Name] = a.URL
		}
		version := strings.TrimPrefix(r.Tag, "v")
		for _, name := range needed(version) {
			if assets[name] == "" {
				continue next
			}
		}
		best, found = v, &Release{Version: version, PageURL: r.PageURL, assets: assets}
	}
	return found, nil
}

func feedURL() string {
	if u := os.Getenv("TSQ_UPDATE_FEED"); u != "" {
		return u // tests and mirrors
	}
	return DefaultFeed
}

func (u *Updater) get(ctx context.Context, url string) (io.ReadCloser, error) {
	if !strings.HasPrefix(url, "https://") && strings.HasPrefix(u.feed, "https://") {
		return nil, fmt.Errorf("refusing to download over an insecure connection: %s", url)
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", "tsq-updater")
	res, err := u.client.Do(req)
	if err != nil {
		return nil, err
	}
	if res.StatusCode != http.StatusOK {
		res.Body.Close()
		return nil, fmt.Errorf("GET %s: HTTP %d", url, res.StatusCode)
	}
	return res.Body, nil
}

func (u *Updater) fetchFeed(ctx context.Context) ([]feedRelease, error) {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	body, err := u.get(ctx, u.feed)
	if err != nil {
		return nil, err
	}
	defer body.Close()
	var feed []feedRelease
	if err := json.NewDecoder(io.LimitReader(body, 16<<20)).Decode(&feed); err != nil {
		return nil, fmt.Errorf("read release list: %w", err)
	}
	return feed, nil
}
