// Verify a Sparkle DMG without mounting it or consulting the Keychain.
import CryptoKit
import Foundation

let input = FileHandle.standardInput.readDataToEndOfFile()
guard CommandLine.arguments.count == 2, input.count == 96,
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: input.prefix(32)),
      let data = try? Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]), options: .mappedIfSafe),
      key.isValidSignature(input.suffix(64), for: data) else {
    exit(1)
}
