import Foundation
import Testing
@testable import CastTapCore

@Suite("Cast Streaming Protocol & Opus Tests")
struct CastStreamingTests {
    @Test func aesNonceDerivationAndRoundTripEncryption() {
        let key: [UInt8] = Array(0..<16)
        let mask: [UInt8] = [
            0xAA, 0xBB, 0xCC, 0xDD, 0x11, 0x22, 0x33, 0x44,
            0x00, 0xFF, 0x0F, 0xF0, 0x55, 0x66, 0x77, 0x88
        ]
        let crypto = CastFrameCrypto(key: key, ivMask: mask)

        // Frame ID 0x01020304 must be big-endian at bytes 8..11 XORed with ivMask
        let nonce = crypto.nonce(forFrameId: 0x0102_0304)
        #expect(nonce.count == 16)
        #expect(Array(nonce[0..<8]) == Array(mask[0..<8]))
        #expect(nonce[8] == (0x01 ^ 0x00))
        #expect(nonce[9] == (0x02 ^ 0xFF))
        #expect(nonce[10] == (0x03 ^ 0x0F))
        #expect(nonce[11] == (0x04 ^ 0xF0))
        #expect(Array(nonce[12..<16]) == Array(mask[12..<16]))

        // Multi-block payload (> 64 bytes exercises CTR counter increment)
        let plaintext = Data((0..<120).map { UInt8($0 & 0xFF) })
        let ct0 = crypto.encrypt(plaintext, frameId: 42)
        let ct1 = crypto.encrypt(plaintext, frameId: 43)
        #expect(ct0.count == plaintext.count)
        #expect(ct0 != plaintext)
        #expect(ct0 != ct1)

        let decrypted = crypto.decrypt(ct0, frameId: 42)
        #expect(decrypted == plaintext)
    }

    @Test func rtpPacketizerHeaderLayoutAndNackRetransmission() {
        let crypto = CastFrameCrypto(
            key: Array(repeating: 0x12, count: 16),
            ivMask: Array(repeating: 0x34, count: 16)
        )
        let packetizer = CastRtpPacketizer(
            ssrc: 0x1122_3344,
            payloadType: 127,
            crypto: crypto,
            initialSequenceNumber: 500,
            maxPayloadSize: 300
        )

        // Single-packet Opus frame
        let opusPayload = Data(repeating: 0xAB, count: 120)
        let (fid0, pkts0) = packetizer.packetizeAudioFrame(opusPayload: opusPayload, rtpTimestamp: 48_000)
        #expect(fid0 == 0)
        #expect(pkts0.count == 1)

        let pkt = pkts0[0]
        #expect(pkt.count == 12 + 7 + 120)
        #expect(pkt[0] == 0x80) // V=2
        #expect(pkt[1] == 0xFF) // M=1 | PT=127
        #expect(pkt[2] == 0x01 && pkt[3] == 0xF4) // seq = 500
        #expect(pkt[4] == 0x00 && pkt[5] == 0x00 && pkt[6] == 0xBB && pkt[7] == 0x80) // ts = 48000
        #expect(pkt[8] == 0x11 && pkt[9] == 0x22 && pkt[10] == 0x33 && pkt[11] == 0x44) // ssrc
        #expect(pkt[12] == 0xC0) // isKeyFrame | hasReferenceFrameId
        #expect(pkt[13] == 0x00) // frameId = 0
        #expect(pkt[14] == 0x00 && pkt[15] == 0x00) // packetId = 0
        #expect(pkt[16] == 0x00 && pkt[17] == 0x00) // maxPacketId = 0
        #expect(pkt[18] == 0x00) // refFrameId = 0

        // Encrypted payload decrypts back to original opus bytes
        let encryptedSlice = Data(pkt.dropFirst(19))
        #expect(crypto.decrypt(encryptedSlice, frameId: 0) == opusPayload)

        // Multi-packet frame & NACK retransmission
        let bigPayload = Data((0..<700).map { UInt8($0 & 0xFF) })
        let (fid1, pkts1) = packetizer.packetizeAudioFrame(opusPayload: bigPayload, rtpTimestamp: 48_480)
        #expect(fid1 == 1)
        #expect(pkts1.count == 3)
        #expect((pkts1[0][1] & 0x80) == 0x00) // not last
        #expect((pkts1[1][1] & 0x80) == 0x00) // not last
        #expect((pkts1[2][1] & 0x80) == 0x80) // last packet has Marker bit set

        // Retransmit packet 0 + bit 1 (packet 2) via bitmask 0b0000_0010
        let retransmits = packetizer.buildRetransmissionPackets(truncatedFrameId: 1, packetId: 0, bitmask: 0x02)
        #expect(retransmits.count == 2)
        #expect(retransmits[0][15] == 0)
        #expect(retransmits[1][15] == 2)

        // Retransmit all packets via 0xFFFF
        let allRetransmits = packetizer.buildRetransmissionPackets(truncatedFrameId: 1, packetId: 0xFFFF, bitmask: 0)
        #expect(allRetransmits.count == 3)

        // Purge up to frame 1 removes frames 0 and 1
        packetizer.purgeAcknowledgedFrames(upToTruncatedFrameId: 1)
        #expect(packetizer.buildRetransmissionPackets(truncatedFrameId: 1, packetId: 0xFFFF, bitmask: 0).isEmpty)
    }

    @Test func rtcpSenderReportAndCastFeedbackParsing() {
        let sr = CastRtcp.buildSenderReport(
            senderSsrc: 0xAABB_CCDD,
            ntpSeconds: 0xE123_4567,
            ntpFraction: 0x89AB_CDEF,
            rtpTimestamp: 96_000,
            packetCount: 100,
            octetCount: 12_345
        )
        #expect(sr.count == 28)
        #expect(sr[0] == 0x80)
        #expect(sr[1] == 200)
        #expect(sr[2] == 0x00 && sr[3] == 0x06)
        #expect(sr[4] == 0xAA && sr[5] == 0xBB && sr[6] == 0xCC && sr[7] == 0xDD)

        // Construct a compound RTCP packet: RR (0 blocks, 8 bytes) + Cast PSFB (24 bytes with 1 NACK)
        var compound = Data()
        // RR: V=2, RC=0, PT=201, len=1 (8 bytes), receiverSsrc=0x00000002
        compound.append(contentsOf: [0x80, 201, 0x00, 0x01, 0x00, 0x00, 0x00, 0x02])
        // Cast PSFB: V=2, FMT=15 (0x8F), PT=206, len=5 (24 bytes)
        compound.append(contentsOf: [0x8F, 206, 0x00, 0x05])
        // receiverSsrc = 2, mediaSsrc = 0xAABBCCDD
        compound.append(contentsOf: [0x00, 0x00, 0x00, 0x02])
        compound.append(contentsOf: [0xAA, 0xBB, 0xCC, 0xDD])
        // "CAST" magic
        compound.append(contentsOf: [0x43, 0x41, 0x53, 0x54])
        // checkpoint=42, lossCount=1, playoutDelay=400 (0x0190)
        compound.append(contentsOf: [42, 1, 0x01, 0x90])
        // Loss field: frameId=43, packetId=0xFFFF, bitmask=0
        compound.append(contentsOf: [43, 0xFF, 0xFF, 0x00])

        let parsed = CastRtcp.parseCompoundPacket(compound)
        #expect(parsed.castFeedbacks.count == 1)
        let fb = parsed.castFeedbacks[0]
        #expect(fb.receiverSsrc == 2)
        #expect(fb.mediaSsrc == 0xAABB_CCDD)
        #expect(fb.checkpointFrameId == 42)
        #expect(fb.currentPlayoutDelayMs == 400)
        #expect(fb.lossFields == [CastRtcp.NackLossField(truncatedFrameId: 43, packetId: 0xFFFF, bitmask: 0)])
    }

    @Test func offerAnswerAndAppAvailabilitySelection() {
        // Prefers 85CDB22F when both are available
        #expect(CastStreamingSession.selectStreamingAppId(from: [
            "85CDB22F": "APP_AVAILABLE",
            "0F5096E8": "APP_AVAILABLE"
        ]) == "85CDB22F")

        // Falls back to 0F5096E8 when only A/V mirroring is available
        #expect(CastStreamingSession.selectStreamingAppId(from: [
            "85CDB22F": "APP_UNAVAILABLE",
            "0F5096E8": "APP_AVAILABLE"
        ]) == "0F5096E8")

        // Returns nil when neither is available
        #expect(CastStreamingSession.selectStreamingAppId(from: [
            "85CDB22F": "APP_UNAVAILABLE",
            "0F5096E8": "APP_UNAVAILABLE"
        ]) == nil)

        // Offer structure check
        let crypto = CastFrameCrypto.generateRandom()
        let offer = CastStreamingSession.makeOfferPayload(
            seqNum: 7,
            ssrc: 123_456,
            targetDelayMs: 400,
            bitRate: 256_000,
            crypto: crypto
        )
        #expect(offer["type"] as? String == "OFFER")
        #expect(offer["seqNum"] as? Int == 7)
        let offerBody = offer["offer"] as? [String: Any]
        #expect(offerBody?["castMode"] as? String == "mirroring")
        let streams = offerBody?["supportedStreams"] as? [[String: Any]]
        #expect(streams?.count == 1)
        #expect(streams?[0]["codecName"] as? String == "opus")
        #expect(streams?[0]["targetDelay"] as? Int == 400)
        #expect(streams?[0]["aesKey"] as? String == crypto.keyHex)
        #expect(streams?[0]["aesIvMask"] as? String == crypto.ivMaskHex)

        // Answer parsing
        let answerJson: [String: Any] = [
            "type": "ANSWER",
            "seqNum": 7,
            "result": "ok",
            "answer": [
                "udpPort": 23456,
                "sendIndexes": [0],
                "ssrcs": [987654]
            ]
        ]
        let parsed = CastStreamingSession.parseAnswer(json: answerJson)
        #expect(parsed == CastStreamingSession.ParsedAnswer(udpPort: 23456, receiverSsrc: 987654, sendIndexes: [0]))

        let rejected: [String: Any] = [
            "type": "ANSWER",
            "seqNum": 7,
            "result": "error"
        ]
        #expect(CastStreamingSession.parseAnswer(json: rejected) == nil)
    }

    @Test func opusFrameEncoderEncodes10msStereoFrames() throws {
        guard OpusFrameEncoder.isAvailable else { return }
        let encoder = try #require(OpusFrameEncoder(bitrate: 256_000))
        defer { encoder.close() }

        var emitted: [(Data, UInt32)] = []
        encoder.onOpusFrame = { data, delta in
            emitted.append((data, delta))
        }

        // Feed 25 ms of 440 Hz stereo sine wave (1200 frames = 2400 Float32 samples)
        // Should emit exactly 2 complete 10 ms frames (480 samples each), leaving 5 ms buffered
        let totalFrames = 1200
        var floats = [Float](repeating: 0, count: totalFrames * 2)
        for i in 0..<totalFrames {
            let sample = sinf(2.0 * Float.pi * 440.0 * Float(i) / 48_000.0) * 0.4
            floats[i * 2] = sample
            floats[i * 2 + 1] = sample
        }
        let pcmData = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        encoder.pushFloat32PCM(pcmData)

        #expect(emitted.count == 2)
        #expect(emitted[0].1 == 480)
        #expect(emitted[1].1 == 480)
        #expect(emitted[0].0.count > 10 && emitted[0].0.count < 1200)
        #expect(emitted[1].0.count > 10 && emitted[1].0.count < 1200)

        let silence = encoder.encodeSilenceFrame()
        #expect(silence != nil && !(silence?.isEmpty ?? true))
    }

    @Test func legacyConfigDecodesWithCastStreamingDefaults() throws {
        let legacyJSON = """
        {
          "settings": {
            "idleDisconnect": 0,
            "launchAtLogin": true,
            "streamFormat": "wav",
            "syncVolume": true,
            "videoSyncLatencyMs": 2250
          },
          "speakers": []
        }
        """
        let decoded = try JSONDecoder().decode(CastTapConfig.self, from: Data(legacyJSON.utf8))
        #expect(decoded.settings.streamingProtocol == .castStreaming)
        #expect(decoded.settings.castTargetDelayMs == 400)
        #expect(decoded.settings.videoSyncLatencyMs == 2250)
    }
}
