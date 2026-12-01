// KeyStoreError.swift — review-sec4 (S10): typed key-store failures.
//
// Reads distinguish "no key" (nil, no error) from "could not read"
// (locked/denied/corrupt); writes report the OSStatus instead of
// discarding it, so a denied read can never later turn an unrelated
// preference save into a key wipe.
import Foundation

public enum KeyStoreError: Error, Sendable, Equatable {
    /// Read blocked (locked keychain, auth denied, interaction not allowed).
    case accessDenied(OSStatus)
    /// Item found but unreadable (bad data, wrong type).
    case decodeFailed
    /// Add/update failed (carries the OSStatus).
    case saveFailed(OSStatus)
    /// Delete failed (carries the OSStatus; "not found" is not an error).
    case deleteFailed(OSStatus)
    /// Add lost a creation race; the slot may already hold the value.
    /// Callers verify with a read-back instead of assuming failure.
    case duplicateItem
    /// Write reported success but the read-back differs.
    case unverified
}
