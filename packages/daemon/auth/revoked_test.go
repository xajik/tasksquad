package auth

import (
	"testing"

	"github.com/zalando/go-keyring"
)

func TestForgetRevoked(t *testing.T) {
	keyring.MockInit()
	signIn := func(cli string) {
		keyring.Set(keychainService, keyIDToken, "id")     //nolint:errcheck
		keyring.Set(keychainService, keyRefreshToken, "r") //nolint:errcheck
		keyring.Set(keychainService, keyCLIToken, cli)     //nolint:errcheck
	}
	signIn("new")
	ForgetRevoked("old") // the answer to a request sent before the user signed in again
	if !IsLoggedIn() {
		t.Fatal("a newer sign-in must be kept")
	}
	ForgetRevoked("new")
	if refresh, _ := keyring.Get(keychainService, keyRefreshToken); IsLoggedIn() || refresh != "" {
		t.Fatal("the revoked login must be deleted")
	}
}
