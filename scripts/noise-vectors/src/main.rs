//! Prints test vectors for the Bitwarden SDK IPC (bitwarden-ipc) wire format: a Noise NN
//! handshake with fixed ephemeral keys, its split keys, transport ciphertexts, the CBOR of every
//! frame type, and the JSON of RPC requests and responses. The serde types are copied from
//! bitwarden-ipc and bitwarden-shared-unlock so that serde, ciborium and serde_json produce the
//! bytes the desktop app does. `Tests/QuickAccessCoreTests/NoiseVectors.swift` holds the output;
//! the response JSON shows the shapes that the fake desktop app in the tests answers with.
#![allow(non_camel_case_types)]

use serde::{Deserialize, Serialize};
use snow::resolvers::{CryptoResolver, DefaultResolver};

#[derive(Serialize, Deserialize, Clone, Copy)]
enum CipherSuite {
    Noise_NN_25519_ChaChaPoly_BLAKE2s,
    Noise_NN_25519_AESGCM_SHA256,
    Noise_NN_P256_AESGCM_SHA256,
}

#[derive(Serialize, Deserialize)]
struct HandshakeStartMessage {
    ciphersuite: CipherSuite,
    noise_frame: Vec<u8>,
}

#[derive(Serialize, Deserialize)]
#[serde(transparent)]
struct HandshakeFinishMessage {
    noise_frame: Vec<u8>,
}

#[derive(Serialize, Deserialize)]
struct TransportFrame {
    payload: serde_bytes::ByteBuf,
    nonce: u64,
}

#[derive(Serialize, Deserialize)]
enum Frame {
    HandshakeStart(HandshakeStartMessage),
    HandshakeFinish(HandshakeFinishMessage),
    TransportFrame(TransportFrame),
    CryptoInvalidated,
}

#[derive(Serialize)]
struct UserIdRequest {
    user_id: String,
}

#[derive(Serialize)]
struct RpcRequestMessage<T> {
    request: T,
    request_id: String,
    request_type: String,
    response_topic: String,
}

#[derive(Serialize)]
enum BiometricsStatus {
    Available,
    UnlockNeeded,
    HardwareUnavailable,
    NotEnabled,
}

#[derive(Serialize)]
struct UnlockBiometricsResponse {
    user_key: Option<String>,
}

#[derive(Serialize)]
enum RpcError {
    RequestDeserialization(String),
    NoHandlerFound,
}

#[derive(Serialize)]
struct RpcResponseMessage<T> {
    result: Result<T, RpcError>,
    request_id: String,
    request_type: String,
}

fn cbor(frame: &Frame) -> Vec<u8> {
    let mut buffer = Vec::new();
    ciborium::into_writer(frame, &mut buffer).unwrap();
    buffer
}

fn print_hex(name: &str, bytes: &[u8]) {
    println!("{name}: {}", hex::encode(bytes));
}

fn print_text(name: &str, bytes: &[u8]) {
    println!("{name}: {}", String::from_utf8(bytes.to_vec()).unwrap());
}

fn transport_encrypt(key: &[u8; 32], nonce: u64, plaintext: &[u8]) -> Vec<u8> {
    let mut cipher = DefaultResolver
        .resolve_cipher(&snow::params::CipherChoice::AESGCM)
        .unwrap();
    cipher.set(key);
    let mut buffer = vec![0u8; plaintext.len() + 16];
    let length = cipher.encrypt(nonce, &[], plaintext, &mut buffer);
    buffer.truncate(length);
    buffer
}

fn main() {
    let protocol_name = "Noise_NN_P256_AESGCM_SHA256";
    let initiator_ephemeral_private_key = [0x11u8; 32];
    let responder_ephemeral_private_key = [0x22u8; 32];

    let mut initiator = snow::Builder::new(protocol_name.parse().unwrap())
        .fixed_ephemeral_key_for_testing_only(&initiator_ephemeral_private_key)
        .build_initiator()
        .unwrap();
    let mut responder = snow::Builder::new(protocol_name.parse().unwrap())
        .fixed_ephemeral_key_for_testing_only(&responder_ephemeral_private_key)
        .build_responder()
        .unwrap();

    let mut buffer = [0u8; 65535];
    let start_length = initiator.write_message(&[], &mut buffer).unwrap();
    let start_message = buffer[..start_length].to_vec();
    responder.read_message(&start_message, &mut buffer).unwrap();
    let finish_length = responder.write_message(&[], &mut buffer).unwrap();
    let finish_message = buffer[..finish_length].to_vec();
    initiator.read_message(&finish_message, &mut buffer).unwrap();

    let (initiator_to_responder, responder_to_initiator) = initiator.dangerously_get_raw_split();
    let (responder_i2r, responder_r2i) = responder.dangerously_get_raw_split();
    assert_eq!(initiator_to_responder, responder_i2r);
    assert_eq!(responder_to_initiator, responder_r2i);

    print_hex("initiator_ephemeral_private_key", &initiator_ephemeral_private_key);
    print_hex("responder_ephemeral_private_key", &responder_ephemeral_private_key);
    print_hex("handshake_start_noise_frame", &start_message);
    print_hex("handshake_finish_noise_frame", &finish_message);
    print_hex("initiator_to_responder_key", &initiator_to_responder);
    print_hex("responder_to_initiator_key", &responder_to_initiator);

    // A finish message whose authentication tag was altered.
    let mut tampered_finish = finish_message.clone();
    let last = tampered_finish.len() - 1;
    tampered_finish[last] ^= 0x01;
    let mut tampered_initiator = snow::Builder::new(protocol_name.parse().unwrap())
        .fixed_ephemeral_key_for_testing_only(&initiator_ephemeral_private_key)
        .build_initiator()
        .unwrap();
    tampered_initiator.write_message(&[], &mut buffer).unwrap();
    assert!(tampered_initiator.read_message(&tampered_finish, &mut buffer).is_err());

    let user_id = "11111111-2222-3333-4444-555555555555";
    let request_id = "00000000-0000-4000-8000-000000000001";
    let request = RpcRequestMessage {
        request: UserIdRequest { user_id: user_id.to_owned() },
        request_id: request_id.to_owned(),
        request_type: "GetBiometricsStatus".to_owned(),
        response_topic: format!("RpcResponseMessage:{request_id}"),
    };
    let request_json = serde_json::to_vec(&request).unwrap();
    print_text("status_request_json", &request_json);
    let request_ciphertext = transport_encrypt(&initiator_to_responder, 1, &request_json);
    print_hex("status_request_ciphertext_nonce_1", &request_ciphertext);

    let status_response = RpcResponseMessage {
        result: Ok(BiometricsStatus::Available),
        request_id: request_id.to_owned(),
        request_type: "GetBiometricsStatus".to_owned(),
    };
    let status_response_json = serde_json::to_vec(&status_response).unwrap();
    print_text("status_response_json", &status_response_json);
    let status_response_ciphertext = transport_encrypt(&responder_to_initiator, 1, &status_response_json);
    print_hex("status_response_ciphertext_nonce_1", &status_response_ciphertext);

    for status in [BiometricsStatus::UnlockNeeded, BiometricsStatus::HardwareUnavailable, BiometricsStatus::NotEnabled] {
        print_text("other_status_json", &serde_json::to_vec(&status).unwrap());
    }
    let unlocked = RpcResponseMessage {
        result: Ok(UnlockBiometricsResponse { user_key: Some("AAAA".to_owned()) }),
        request_id: request_id.to_owned(),
        request_type: "UnlockBiometrics".to_owned(),
    };
    print_text("unlock_response_json", &serde_json::to_vec(&unlocked).unwrap());
    let cancelled = RpcResponseMessage::<UnlockBiometricsResponse> {
        result: Ok(UnlockBiometricsResponse { user_key: None }),
        request_id: request_id.to_owned(),
        request_type: "UnlockBiometrics".to_owned(),
    };
    print_text("cancelled_unlock_response_json", &serde_json::to_vec(&cancelled).unwrap());
    let no_handler = RpcResponseMessage::<BiometricsStatus> {
        result: Err(RpcError::NoHandlerFound),
        request_id: request_id.to_owned(),
        request_type: "GetBiometricsStatus".to_owned(),
    };
    print_text("no_handler_response_json", &serde_json::to_vec(&no_handler).unwrap());
    let bad_request = RpcResponseMessage::<BiometricsStatus> {
        result: Err(RpcError::RequestDeserialization("invalid".to_owned())),
        request_id: request_id.to_owned(),
        request_type: "GetBiometricsStatus".to_owned(),
    };
    print_text("bad_request_response_json", &serde_json::to_vec(&bad_request).unwrap());

    print_hex(
        "handshake_start_frame_cbor",
        &cbor(&Frame::HandshakeStart(HandshakeStartMessage {
            ciphersuite: CipherSuite::Noise_NN_P256_AESGCM_SHA256,
            noise_frame: start_message.clone(),
        })),
    );
    print_hex(
        "handshake_finish_frame_cbor",
        &cbor(&Frame::HandshakeFinish(HandshakeFinishMessage { noise_frame: finish_message.clone() })),
    );
    print_hex(
        "status_request_transport_frame_cbor",
        &cbor(&Frame::TransportFrame(TransportFrame {
            payload: serde_bytes::ByteBuf::from(request_ciphertext.clone()),
            nonce: 1,
        })),
    );
    print_hex(
        "status_response_transport_frame_cbor",
        &cbor(&Frame::TransportFrame(TransportFrame {
            payload: serde_bytes::ByteBuf::from(status_response_ciphertext.clone()),
            nonce: 1,
        })),
    );
    print_hex(
        "large_nonce_transport_frame_cbor",
        &cbor(&Frame::TransportFrame(TransportFrame {
            payload: serde_bytes::ByteBuf::from(vec![0xAB; 300]),
            nonce: 0x0102_0304_0506_0708,
        })),
    );
    print_hex("crypto_invalidated_frame_cbor", &cbor(&Frame::CryptoInvalidated));
}
