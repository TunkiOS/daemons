import Foundation
import CommonCrypto

/// Bluetooth LE security primitives. Multibyte Bluetooth values are in little-endian
/// wire order at this interface; the underlying AES library uses big-endian blocks.
public enum SMPAlgorithms {
    public static func random(count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    private static func block(key: Data, input: Data) throws -> Data {
        guard key.count == 16, input.count == 16 else { throw BluetoothHostError.invalidParameter }
        // CryptoKit has no single-block AES, so the system CommonCrypto provides it.
        let key = Array(key), input = Array(input)
        var output = [UInt8](repeating: 0, count: 16)
        var count = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                             key, key.count, nil, input, input.count, &output, output.count, &count)
        guard status == kCCSuccess, count == output.count else { throw BluetoothHostError.unavailable }
        return Data(output)
    }

    private static func xor(_ lhs: Data, _ rhs: Data) -> Data { Data(zip(lhs, rhs).map { $0 ^ $1 }) }

    private static func double(_ block: Data) -> Data {
        var output = Array(block)
        var carry: UInt8 = 0
        for index in output.indices.reversed() {
            let next = output[index] >> 7
            output[index] = (output[index] << 1) | carry
            carry = next
        }
        if carry != 0 { output[15] ^= 0x87 }
        return Data(output)
    }

    /// RFC 4493 AES-CMAC using conventional most-significant-byte-first ordering.
    public static func cmac(key: Data, message: Data) throws -> Data {
        let first = double(try block(key: key, input: Data(repeating: 0, count: 16)))
        let second = double(first)
        let blocks = max(1, (message.count + 15) / 16)
        var value = Data(repeating: 0, count: 16)
        for index in 0..<(blocks - 1) {
            let input = Data(message[(index * 16)..<(index * 16 + 16)])
            value = try block(key: key, input: xor(value, input))
        }
        var last = Data(message.dropFirst((blocks - 1) * 16))
        if last.count == 16 { last = xor(last, first) }
        else {
            last.append(0x80)
            last += Data(repeating: 0, count: 16 - last.count)
            last = xor(last, second)
        }
        return try block(key: key, input: xor(value, last))
    }

    public static func encrypt(key: Data, plaintext: Data) throws -> Data {
        Data(try block(key: Data(key.reversed()), input: Data(plaintext.reversed())).reversed())
    }

    public static func ah(key: Data, random: Data) throws -> Data {
        guard random.count == 3 else { throw BluetoothHostError.invalidParameter }
        return Data(try encrypt(key: key, plaintext: random + Data(repeating: 0, count: 13)).prefix(3))
    }

    public static func c1(key: Data, random: Data, request: Data, response: Data,
                          initiatorType: UInt8, responderType: UInt8, initiator: Data, responder: Data) throws -> Data {
        guard random.count == 16, request.count == 7, response.count == 7, initiator.count == 6, responder.count == 6 else { throw BluetoothHostError.invalidParameter }
        let p1 = Data([initiatorType & 1, responderType & 1]) + request + response
        let p2 = responder + initiator + Data(repeating: 0, count: 4)
        return try encrypt(key: key, plaintext: xor(try encrypt(key: key, plaintext: xor(random, p1)), p2))
    }

    public static func s1(key: Data, responderRandom: Data, initiatorRandom: Data) throws -> Data {
        guard responderRandom.count == 16, initiatorRandom.count == 16 else { throw BluetoothHostError.invalidParameter }
        return try encrypt(key: key, plaintext: Data(initiatorRandom.prefix(8)) + Data(responderRandom.prefix(8)))
    }

    public static func f4(u: Data, v: Data, nonce: Data, z: UInt8) throws -> Data {
        guard u.count == 32, v.count == 32, nonce.count == 16 else { throw BluetoothHostError.invalidParameter }
        let mac = try cmac(key: Data(nonce.reversed()), message: Data(u.reversed()) + Data(v.reversed()) + Data([z]))
        return Data(mac.reversed())
    }

    public static func f5(secret: Data, initiatorNonce: Data, responderNonce: Data, initiator: Data, responder: Data) throws -> (macKey: Data, ltk: Data) {
        guard secret.count == 32, initiatorNonce.count == 16, responderNonce.count == 16, initiator.count == 7, responder.count == 7 else { throw BluetoothHostError.invalidParameter }
        let salt = Data([0x6c,0x88,0x83,0x91,0xaa,0xf5,0xa5,0x38,0x60,0x37,0x0b,0xdb,0x5a,0x60,0x83,0xbe])
        let key = try cmac(key: salt, message: Data(secret.reversed()))
        var message = Data("btle".utf8)
        for part in [initiatorNonce, responderNonce, initiator, responder] { message.append(contentsOf: part.reversed()) }
        message.append(contentsOf: [1, 0])
        return (Data(try cmac(key: key, message: Data([0]) + message).reversed()), Data(try cmac(key: key, message: Data([1]) + message).reversed()))
    }

    public static func f6(key: Data, nonce1: Data, nonce2: Data, r: Data, io: Data, address1: Data, address2: Data) throws -> Data {
        guard nonce1.count == 16, nonce2.count == 16, r.count == 16, io.count == 3, address1.count == 7, address2.count == 7 else { throw BluetoothHostError.invalidParameter }
        var message = Data()
        for part in [nonce1, nonce2, r, io, address1, address2] { message.append(contentsOf: part.reversed()) }
        return Data(try cmac(key: Data(key.reversed()), message: message).reversed())
    }

    public static func numericComparison(u: Data, v: Data, nonce1: Data, nonce2: Data) throws -> UInt32 {
        guard u.count == 32, v.count == 32, nonce1.count == 16, nonce2.count == 16 else { throw BluetoothHostError.invalidParameter }
        var message = Data()
        for part in [u, v, nonce2] { message.append(contentsOf: part.reversed()) }
        let mac = try cmac(key: Data(nonce1.reversed()), message: message)
        var value: UInt32 = 0
        for byte in mac.suffix(4) { value = (value << 8) | UInt32(byte) }
        return value % 1_000_000
    }

    /// Compare fixed-length authentication values without an early mismatch exit.
    public static func equal(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
