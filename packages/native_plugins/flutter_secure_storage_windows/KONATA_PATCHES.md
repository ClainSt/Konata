# Konata portable credentials

The existing local FFI adapter now stores DPAPI-protected ciphertext beneath the
portable application support directory, rather than writing Credential Manager.
Read-only legacy migration occurs once per requested key; encrypted tombstones
prevent deleted keys from reappearing. The old credentials remain as rollback.
DPAPI retains Windows account protection: moving the folder on the same account
works; a different Windows account/machine requires entering credentials again.
Unreadable ciphertext is retained. Only an explicit missing-path result can
trigger legacy migration; access errors and occupied non-file paths fail closed.
Reads use one file handle and enforce a bounded ciphertext length. Bulk
enumeration includes only readable, canonically named entries without invoking
legacy migration. An explicit write can replace an unreadable value.
No plaintext fallback or new crypto library is introduced. The isolated
test/credential_manager_storage_test.dart uses synthetic credentials and actual
Windows DPAPI without reading or writing the user's credential store.
