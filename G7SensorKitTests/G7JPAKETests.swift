//
//  G7JPAKETests.swift
//  G7SensorKitTests
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import CryptoKit
import XCTest
@testable import G7SensorKit

/// Stands in for the sensor's half of the EC-JPAKE exchange so the handshake
/// can be driven end to end without hardware. It runs the mirror-image
/// algorithm: if both halves land on the same secret, our half is doing the
/// protocol and not merely agreeing with itself.
private final class SimulatedSensor {
    /// The identifier the sensor attaches to its own proofs.
    static let party = Array("server".utf8)

    private let pin: G7BigUInt
    private let privateKey1: G7BigUInt
    private let privateKey2: G7BigUInt
    let publicKey1: G7P256Point
    let publicKey2: G7P256Point

    init(pairingCode: String, seed: UInt8) {
        pin = G7BigUInt(bigEndianBytes: Data(pairingCode.utf8))
        privateKey1 = G7BigUInt(bigEndianBytes: Data((0 ..< 32).map { UInt8(truncatingIfNeeded: $0 &+ seed) }))
            .modulo(G7P256.order - G7BigUInt(2)) + .one
        privateKey2 = G7BigUInt(bigEndianBytes: Data((0 ..< 32).map { UInt8(truncatingIfNeeded: $0 &* 3 &+ seed) }))
            .modulo(G7P256.order - G7BigUInt(2)) + .one
        publicKey1 = G7P256.multiplyGenerator(by: privateKey1)
        publicKey2 = G7P256.multiplyGenerator(by: privateKey2)
    }

    var round1: G7PCert {
        cert(base: G7P256.generator, publicKey: publicKey1, privateKey: privateKey1, randomizer: scalar(11))
    }

    var round2: G7PCert {
        cert(base: G7P256.generator, publicKey: publicKey2, privateKey: privateKey2, randomizer: scalar(23))
    }

    /// Mirror of the client's round 3: base is our two public keys plus the
    /// sensor's first, blinded by the sensor's second private key times the pin.
    func round3(clientRound1: G7PCert, clientRound2: G7PCert) -> G7PCert {
        let base = G7P256.add(G7P256.add(clientRound1.publicKey, clientRound2.publicKey), publicKey1)
        let blinded = G7BigUInt.mulMod(privateKey2, pin, G7P256.order)
        return cert(
            base: base,
            publicKey: G7P256.multiply(base, by: blinded),
            privateKey: blinded,
            randomizer: scalar(37)
        )
    }

    /// Mirror of the client's key derivation.
    func sharedSecret(clientRound2: G7PCert, clientRound3: G7PCert) -> Data {
        let blinded = G7BigUInt.mulMod(privateKey2, pin, G7P256.order)
        let unblind = G7BigUInt.subMod(.zero, blinded, G7P256.order)
        let shared = G7P256.multiply(
            G7P256.add(clientRound3.publicKey, G7P256.multiply(clientRound2.publicKey, by: unblind)),
            by: privateKey2
        )
        return Data(SHA256.hash(data: shared.x.bigEndianBytes(paddedTo: 32)))
    }

    private func scalar(_ seed: UInt8) -> G7BigUInt {
        G7BigUInt(bigEndianBytes: Data((0 ..< 32).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ seed) }))
            .modulo(G7P256.order - G7BigUInt(2)) + .one
    }

    private func cert(
        base: G7P256Point,
        publicKey: G7P256Point,
        privateKey: G7BigUInt,
        randomizer: G7BigUInt
    ) -> G7PCert {
        let proofPoint = G7P256.multiply(base, by: randomizer)
        let challenge = SimulatedSensor.transcriptHash(
            base: base,
            proofPoint: proofPoint,
            publicKey: publicKey,
            party: SimulatedSensor.party
        )
        let proof = G7BigUInt.subMod(
            randomizer,
            G7BigUInt.mulMod(challenge, privateKey, G7P256.order),
            G7P256.order
        )
        return G7PCert(publicKey: publicKey, proofPoint: proofPoint, proof: proof)
    }

    static func transcriptHash(
        base: G7P256Point,
        proofPoint: G7P256Point,
        publicKey: G7P256Point,
        party: [UInt8]
    ) -> G7BigUInt {
        var buffer = Data()
        for point in [base, proofPoint, publicKey] {
            let bytes = [UInt8](point.uncompressedBytes)
            buffer.appendBigEndian(UInt32(bytes.count))
            buffer.append(contentsOf: bytes)
        }
        buffer.appendBigEndian(UInt32(party.count))
        buffer.append(contentsOf: party)
        return G7BigUInt(bigEndianBytes: Data(SHA256.hash(data: buffer))).modulo(G7P256.order)
    }
}

class G7JPAKETests: XCTestCase {

    /// Runs a full exchange and returns what each side derived.
    private func exchange(
        clientCode: String,
        sensorCode: String,
        seed: UInt8 = 5
    ) throws -> (client: Data, sensor: Data, clientJPAKE: G7JPAKE, sensor1: G7PCert, sensor3: G7PCert) {
        let jpake = G7JPAKE(pairingCode: clientCode)
        let sensor = SimulatedSensor(pairingCode: sensorCode, seed: seed)

        let sensorRound1 = sensor.round1
        let clientRound1 = try G7PCert(data: jpake.makeRound1())

        let sensorRound2 = sensor.round2
        let clientRound2 = try G7PCert(data: jpake.makeRound2())

        let sensorRound3 = sensor.round3(clientRound1: clientRound1, clientRound2: clientRound2)
        let clientSecret = try jpake.deriveSharedSecret(peerRound2: sensorRound2, peerRound3: sensorRound3)
        let clientRound3 = try G7PCert(data: jpake.makeRound3(peerRound1: sensorRound1, peerRound2: sensorRound2))

        let sensorSecret = sensor.sharedSecret(clientRound2: clientRound2, clientRound3: clientRound3)
        return (clientSecret, sensorSecret, jpake, sensorRound1, sensorRound3)
    }

    func testBothSidesDeriveTheSameSecret() throws {
        let result = try exchange(clientCode: "1155", sensorCode: "1155")
        XCTAssertEqual(result.client.count, 32)
        XCTAssertEqual(result.client, result.sensor)
    }

    func testDerivedSecretVariesWithTheSensorKeys() throws {
        let first = try exchange(clientCode: "1155", sensorCode: "1155", seed: 5)
        let second = try exchange(clientCode: "1155", sensorCode: "1155", seed: 99)
        XCTAssertNotEqual(first.client, second.client)
    }

    /// A wrong code still completes the exchange cryptographically; the two
    /// sides simply land on different keys, which is why the AES challenge
    /// later in the handshake is where a wrong code actually surfaces.
    func testWrongCodeYieldsDisagreeingSecrets() throws {
        let result = try exchange(clientCode: "1155", sensorCode: "9999")
        XCTAssertEqual(result.client.count, 32)
        XCTAssertNotEqual(result.client, result.sensor)
    }

    func testSensorProofsValidate() throws {
        let result = try exchange(clientCode: "1155", sensorCode: "1155")
        XCTAssertTrue(result.clientJPAKE.validateRound1Or2(result.sensor1))
        XCTAssertTrue(result.clientJPAKE.validateRound3(peerRound1: result.sensor1, peerRound3: result.sensor3))
    }

    /// A round-1 proof as a sensor would make it, over the given party identifier.
    private func sensorProof(party: [UInt8]) -> G7PCert {
        let privateKey = G7BigUInt(7_654_321)
        let randomizer = G7BigUInt(1_234_567)
        let publicKey = G7P256.multiplyGenerator(by: privateKey)
        let proofPoint = G7P256.multiplyGenerator(by: randomizer)
        let challenge = SimulatedSensor.transcriptHash(
            base: G7P256.generator, proofPoint: proofPoint, publicKey: publicKey, party: party
        )
        let proof = G7BigUInt.subMod(randomizer, G7BigUInt.mulMod(challenge, privateKey, G7P256.order), G7P256.order)
        return G7PCert(publicKey: publicKey, proofPoint: proofPoint, proof: proof)
    }

    /// Proofs are checked against "server", and not against the byte-swapped form of it.
    func testSensorProofsAreCheckedAgainstTheServerIdentifier() {
        let jpake = G7JPAKE(pairingCode: "1155")
        XCTAssertTrue(jpake.validateRound1Or2(sensorProof(party: Array("server".utf8))))
        XCTAssertFalse(jpake.validateRound1Or2(sensorProof(party: [0x37, 0x56, 0x27, 0x67, 0x56, 0x27])))
    }

    func testTamperedSensorProofIsRejected() throws {
        let result = try exchange(clientCode: "1155", sensorCode: "1155")
        let tampered = G7PCert(
            publicKey: result.sensor1.publicKey,
            proofPoint: result.sensor1.proofPoint,
            proof: G7BigUInt.addMod(result.sensor1.proof, .one, G7P256.order)
        )
        XCTAssertFalse(result.clientJPAKE.validateRound1Or2(tampered))
    }

    func testOurProofsWouldValidateAtTheSensor() throws {
        // Verify our round-1 cert the way the sensor would: same Schnorr
        // check, but against the "client" party identifier.
        let jpake = G7JPAKE(pairingCode: "1155")
        let ourRound1 = try G7PCert(data: jpake.makeRound1())
        let challenge = SimulatedSensor.transcriptHash(
            base: G7P256.generator,
            proofPoint: ourRound1.proofPoint,
            publicKey: ourRound1.publicKey,
            party: Array("client".utf8)
        )
        let recomputed = G7P256.add(
            G7P256.multiply(G7P256.generator, by: ourRound1.proof),
            G7P256.multiply(ourRound1.publicKey, by: challenge)
        )
        XCTAssertEqual(recomputed, ourRound1.proofPoint)
    }

    /// A fixed randomizer in the round-3 proof would let anyone who captured
    /// the pairing solve the proof for the blinded key, try the 10,000 codes
    /// against our round-2 public key, and rebuild the session key. Each run
    /// must commit to a fresh one.
    func testRound3DrawsAFreshRandomizer() throws {
        // Rounds 1 and 2 draw a private key and a randomizer each (four
        // draws), identical in both runs. Only the fifth draw, the round-3
        // randomizer, differs between the runs.
        func makeRound3(run: UInt8) throws -> G7PCert {
            var draws = 0
            let jpake = G7JPAKE(pairingCode: "1155", random: { count in
                draws += 1
                return Data(repeating: draws <= 4 ? 0x42 : run, count: count)
            })
            let sensor = SimulatedSensor(pairingCode: "1155", seed: 5)
            _ = jpake.makeRound1()
            _ = jpake.makeRound2()
            return try G7PCert(data: jpake.makeRound3(peerRound1: sensor.round1, peerRound2: sensor.round2))
        }
        let first = try makeRound3(run: 1)
        let second = try makeRound3(run: 2)
        XCTAssertEqual(first.publicKey, second.publicKey)
        XCTAssertNotEqual(first.proofPoint, second.proofPoint)
    }

    /// Our round-3 proof verifies under the standard Schnorr check, which is
    /// all a verifier needs: it never has to know the randomizer.
    func testOurRound3ProofVerifiesWithoutKnowingTheRandomizer() throws {
        let jpake = G7JPAKE(pairingCode: "1155")
        let sensor = SimulatedSensor(pairingCode: "1155", seed: 5)
        let ourRound1 = try G7PCert(data: jpake.makeRound1())
        _ = jpake.makeRound2()
        let ourRound3 = try G7PCert(data: jpake.makeRound3(peerRound1: sensor.round1, peerRound2: sensor.round2))
        let base = G7P256.add(G7P256.add(ourRound1.publicKey, sensor.round1.publicKey), sensor.round2.publicKey)
        let challenge = SimulatedSensor.transcriptHash(
            base: base,
            proofPoint: ourRound3.proofPoint,
            publicKey: ourRound3.publicKey,
            party: Array("client".utf8)
        )
        let recomputed = G7P256.add(
            G7P256.multiply(base, by: ourRound3.proof),
            G7P256.multiply(ourRound3.publicKey, by: challenge)
        )
        XCTAssertEqual(recomputed, ourRound3.proofPoint)
    }

    func testCertEncodingRoundTrip() throws {
        let jpake = G7JPAKE(pairingCode: "1155")
        let encoded = jpake.makeRound1()
        XCTAssertEqual(encoded.count, G7PCert.byteCount)
        let decoded = try G7PCert(data: encoded)
        XCTAssertEqual(decoded.encoded, encoded)
        XCTAssertTrue(G7P256.isOnCurve(decoded.publicKey))
        XCTAssertTrue(G7P256.isOnCurve(decoded.proofPoint))
    }

    func testCertRejectsWrongLength() {
        XCTAssertThrowsError(try G7PCert(data: Data(repeating: 0, count: 159)))
        XCTAssertThrowsError(try G7PCert(data: Data(repeating: 0, count: 161)))
    }

    /// A point with y = 0 is not on P-256, but the doubling formula treats it
    /// as a point of order two, so without validation it pins the shared
    /// point to a value that does not depend on the pairing code.
    private static let orderTwoLookalike = G7P256Point(x: .zero, y: .zero)

    private func forgedCert(_ point: G7P256Point) -> G7PCert {
        G7PCert(publicKey: point, proofPoint: G7P256.generator, proof: .one)
    }

    func testDerivationRejectsAnOffCurveRound2Key() {
        let jpake = G7JPAKE(pairingCode: "1155")
        let sensor = SimulatedSensor(pairingCode: "1155", seed: 5)
        _ = jpake.makeRound1()
        let clientRound2 = try! G7PCert(data: jpake.makeRound2())
        let sensorRound3 = sensor.round3(clientRound1: sensor.round1, clientRound2: clientRound2)
        XCTAssertThrowsError(try jpake.deriveSharedSecret(
            peerRound2: forgedCert(G7JPAKETests.orderTwoLookalike),
            peerRound3: sensorRound3
        )) { error in
            XCTAssertEqual(error as? G7JPAKEError, .invalidPeerPoint)
        }
    }

    func testDerivationRejectsAnOffCurveRound3Key() {
        let jpake = G7JPAKE(pairingCode: "1155")
        let sensor = SimulatedSensor(pairingCode: "1155", seed: 5)
        _ = jpake.makeRound1()
        _ = jpake.makeRound2()
        XCTAssertThrowsError(try jpake.deriveSharedSecret(
            peerRound2: sensor.round2,
            peerRound3: forgedCert(G7JPAKETests.orderTwoLookalike)
        )) { error in
            XCTAssertEqual(error as? G7JPAKEError, .invalidPeerPoint)
        }
    }

    func testRound3RejectsOffCurveSensorKeys() {
        let jpake = G7JPAKE(pairingCode: "1155")
        let sensor = SimulatedSensor(pairingCode: "1155", seed: 5)
        _ = jpake.makeRound1()
        _ = jpake.makeRound2()
        let offCurve = G7P256Point(x: G7P256.generator.x, y: G7BigUInt.addMod(G7P256.generator.y, .one, G7P256.p))
        XCTAssertThrowsError(try jpake.makeRound3(peerRound1: forgedCert(offCurve), peerRound2: sensor.round2))
        XCTAssertThrowsError(try jpake.makeRound3(peerRound1: sensor.round1, peerRound2: forgedCert(offCurve)))
    }

    func testSensorRound2ProofValidates() {
        let jpake = G7JPAKE(pairingCode: "1155")
        let sensor = SimulatedSensor(pairingCode: "1155", seed: 5)
        XCTAssertTrue(jpake.validateRound1Or2(sensor.round2))
    }

    func testProofWithOffCurvePointsIsRejected() {
        let jpake = G7JPAKE(pairingCode: "1155")
        let sensor = SimulatedSensor(pairingCode: "1155", seed: 5)
        let offCurve = G7P256Point(x: G7P256.generator.x, y: G7BigUInt.addMod(G7P256.generator.y, .one, G7P256.p))
        XCTAssertFalse(jpake.validateRound1Or2(forgedCert(G7JPAKETests.orderTwoLookalike)))
        XCTAssertFalse(jpake.validateRound1Or2(G7PCert(publicKey: offCurve, proofPoint: sensor.round1.proofPoint, proof: sensor.round1.proof)))
        XCTAssertFalse(jpake.validateRound1Or2(G7PCert(publicKey: sensor.round1.publicKey, proofPoint: offCurve, proof: sensor.round1.proof)))
    }

    /// A peer that sets its round-1 key to `k*G - X1` knows the discrete log
    /// of our round-3 base, so our round 3 would let it test pairing codes
    /// offline. It cannot prove knowledge of that key's private key, so the
    /// check that gates our round 3 fails.
    func testKeyBuiltFromOursFailsItsProof() throws {
        let jpake = G7JPAKE(pairingCode: "1155")
        let ourRound1 = try G7PCert(data: jpake.makeRound1())
        _ = jpake.makeRound2()
        let negatedOurs = G7P256Point(x: ourRound1.publicKey.x, y: G7BigUInt.subMod(.zero, ourRound1.publicKey.y, G7P256.p))
        let chosenKey = G7P256.add(G7P256.multiplyGenerator(by: G7BigUInt(424_242)), negatedOurs)
        XCTAssertTrue(G7P256.isOnCurve(chosenKey))
        let randomizer = G7BigUInt(31_337)
        let forged = G7PCert(publicKey: chosenKey, proofPoint: G7P256.multiplyGenerator(by: randomizer), proof: randomizer)
        XCTAssertFalse(jpake.validateRound1Or2(forged))
    }

    func testCoordinatesAtOrAboveThePrimeAreRejected() {
        let unreduced = G7P256Point(x: G7P256.generator.x + G7P256.p, y: G7P256.generator.y)
        XCTAssertThrowsError(try G7JPAKE.requireValidPeerPoint(unreduced))
        XCTAssertThrowsError(try G7JPAKE.requireValidPeerPoint(.infinity))
        XCTAssertNoThrow(try G7JPAKE.requireValidPeerPoint(G7P256.generator))
    }

    func testOutOfOrderUse() {
        let jpake = G7JPAKE(pairingCode: "1155")
        let sensor = SimulatedSensor(pairingCode: "1155", seed: 5)
        XCTAssertThrowsError(try jpake.makeRound3(peerRound1: sensor.round1, peerRound2: sensor.round2))
        XCTAssertFalse(jpake.validateRound3(peerRound1: sensor.round1, peerRound3: sensor.round1))
    }
}
