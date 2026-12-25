use anyhow::{Context, Result};
use rcgen::{CertificateParams, DistinguishedName, DnType, KeyPair};
use ring::signature::{UnparsedPublicKey};
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::server::danger::{ClientCertVerified, ClientCertVerifier};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, ServerName, UnixTime};
use rustls::{ClientConfig, ServerConfig, DigitallySignedStruct, SignatureScheme, DistinguishedName as DName};
use sha2::{Digest, Sha256};
use std::sync::Arc;
use x509_parser::prelude::*;

/// Build a client config that pins the server's certificate fingerprint.
pub fn make_client_config(
    our_certs: Vec<CertificateDer<'static>>,
    our_key: PrivateKeyDer<'static>,
    peer_fingerprint: String, // uppercase hex SHA-256(DER)
) -> Result<ClientConfig> {
    let verifier = Arc::new(FingerprintVerifier {
        expected_fp: peer_fingerprint,
        is_client: true,
    });
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let mut config = ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .context("selecting TLS versions")?
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_no_client_auth();
    config.enable_sni = false;
    config.alpn_protocols = vec![b"http/1.1".to_vec()]; // NFS doesn't use ALPN but some TLS stacks require it
    Ok(config)
}

/// Build a server config that pins the client's certificate fingerprint.
pub fn make_server_config(
    our_certs: Vec<CertificateDer<'static>>,
    our_key: PrivateKeyDer<'static>,
    peer_fingerprint: String, // uppercase hex SHA-256(DER)
) -> Result<ServerConfig> {
    let verifier = Arc::new(FingerprintVerifier {
        expected_fp: peer_fingerprint,
        is_client: false,
    });
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let mut config = ServerConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .context("selecting TLS versions")?
        .with_client_cert_verifier(verifier)
        .with_single_cert(our_certs, our_key)
        .context("build server config")?;
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    Ok(config)
}

/// Generate a fresh self-signed cert for a single fex transfer (ephemeral).
pub fn generate_ephemeral_cert() -> Result<(Vec<CertificateDer<'static>>, PrivateKeyDer<'static>, String)> {
    let mut params = CertificateParams::default();
    params.distinguished_name = DistinguishedName::new();
    params.distinguished_name.push(DnType::CommonName, "Lenovo");
    params.distinguished_name.push(DnType::OrganizationName, "Lenovo");
    params.distinguished_name.push(DnType::OrganizationalUnitName, "MBG");
    params.distinguished_name.push(DnType::CountryName, "CN");
    params.is_ca = rcgen::IsCa::NoCa;

    let key_pair = KeyPair::generate().context("generate keypair")?;
    let cert = params.self_signed(&key_pair).context("self-sign cert")?;

    let cert_pem = cert.pem();
    let key_pem = key_pair.serialize_pem();

    let der = cert.der();
    let mut hasher = Sha256::new();
    hasher.update(der);
    let fingerprint = hex::encode_upper(hasher.finalize()); // fex uses lowercase, but we store uppercase

    let certs = rustls_pemfile::certs(&mut cert_pem.as_bytes())
        .context("parse cert")?
        .into_iter()
        .map(CertificateDer::from)
        .collect();
    let mut keys = rustls_pemfile::pkcs8_private_keys(&mut key_pem.as_bytes())
        .context("parse key")?;
    anyhow::ensure!(!keys.is_empty(), "no private key found");
    let key_bytes = keys.remove(0);
    let key = PrivateKeyDer::from(PrivatePkcs8KeyDer::from(key_bytes));

    Ok((certs, key, fingerprint))
}

/// A certificate verifier that pins the peer's certificate by SHA-256(DER) fingerprint.
/// Bypasses webpki because the phone's cert is X.509 v1 (webpki rejects v1).
#[derive(Debug)]
struct FingerprintVerifier {
    expected_fp: String,
    is_client: bool,
}

impl ServerCertVerifier for FingerprintVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        verify_fingerprint(end_entity, &self.expected_fp)
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_signature(message, cert, dss)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_signature(message, cert, dss)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        vec![
            SignatureScheme::RSA_PKCS1_SHA256,
            SignatureScheme::RSA_PKCS1_SHA384,
            SignatureScheme::RSA_PKCS1_SHA512,
            SignatureScheme::RSA_PSS_SHA256,
            SignatureScheme::RSA_PSS_SHA384,
            SignatureScheme::RSA_PSS_SHA512,
            SignatureScheme::ECDSA_NISTP256_SHA256,
            SignatureScheme::ECDSA_NISTP384_SHA384,
            SignatureScheme::ECDSA_NISTP521_SHA512,
            SignatureScheme::ED25519,
        ]
    }
}

impl ClientCertVerifier for FingerprintVerifier {
    fn verify_client_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _now: UnixTime,
    ) -> Result<ClientCertVerified, rustls::Error> {
        verify_fingerprint(end_entity, &self.expected_fp).map(|_| ClientCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_signature(message, cert, dss)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_signature(message, cert, dss)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        vec![
            SignatureScheme::RSA_PKCS1_SHA256,
            SignatureScheme::RSA_PKCS1_SHA384,
            SignatureScheme::RSA_PKCS1_SHA512,
            SignatureScheme::RSA_PSS_SHA256,
            SignatureScheme::RSA_PSS_SHA384,
            SignatureScheme::RSA_PSS_SHA512,
            SignatureScheme::ECDSA_NISTP256_SHA256,
            SignatureScheme::ECDSA_NISTP384_SHA384,
            SignatureScheme::ECDSA_NISTP521_SHA512,
            SignatureScheme::ED25519,
        ]
    }

    fn offer_client_auth(&self) -> bool {
        true
    }

    fn client_auth_mandatory(&self) -> bool {
        true
    }

    fn root_hint_subjects(&self) -> &[DName] {
        &[]
    }
}

/// Verify the certificate's SHA-256(DER) fingerprint matches expected (case-insensitive).
fn verify_fingerprint(cert: &CertificateDer<'_>, expected_fp: &str) -> Result<ServerCertVerified, rustls::Error> {
    let mut hasher = Sha256::new();
    hasher.update(cert.as_ref());
    let actual = hex::encode_upper(hasher.finalize());
    if actual.eq_ignore_ascii_case(expected_fp) {
        Ok(ServerCertVerified::assertion())
    } else {
        tracing::error!(expected = %expected_fp, actual = %actual, "cert fingerprint mismatch");
        Err(rustls::Error::General("certificate fingerprint mismatch".into()))
    }
}

/// Verify a TLS handshake signature using the cert's public key directly (bypassing webpki).
/// This is needed because the phone's cert is X.509 v1 which webpki rejects.
fn verify_signature(
    message: &[u8],
    cert: &CertificateDer<'_>,
    dss: &DigitallySignedStruct,
) -> Result<HandshakeSignatureValid, rustls::Error> {
    // Parse the certificate to extract the public key
    let (_, cert_parsed) = X509Certificate::from_der(cert.as_ref())
        .map_err(|_| rustls::Error::General("failed to parse cert".into()))?;
    let spki = cert_parsed.tbs_certificate.subject_pki;

    use ring::signature::VerificationAlgorithm;

    // The signature to check is the one the peer made for this handshake, so the algorithm
    // is the negotiated scheme (dss.scheme()) - not the algorithm the certificate itself was
    // signed with, and not its subjectPublicKeyInfo algorithm, which only names the key type.
    let algo: &dyn VerificationAlgorithm = match dss.scheme {
        SignatureScheme::RSA_PKCS1_SHA256 => &ring::signature::RSA_PKCS1_2048_8192_SHA256,
        SignatureScheme::RSA_PKCS1_SHA384 => &ring::signature::RSA_PKCS1_2048_8192_SHA384,
        SignatureScheme::RSA_PKCS1_SHA512 => &ring::signature::RSA_PKCS1_2048_8192_SHA512,
        SignatureScheme::RSA_PSS_SHA256 => &ring::signature::RSA_PSS_2048_8192_SHA256,
        SignatureScheme::RSA_PSS_SHA384 => &ring::signature::RSA_PSS_2048_8192_SHA384,
        SignatureScheme::RSA_PSS_SHA512 => &ring::signature::RSA_PSS_2048_8192_SHA512,
        SignatureScheme::ECDSA_NISTP256_SHA256 => &ring::signature::ECDSA_P256_SHA256_ASN1,
        SignatureScheme::ECDSA_NISTP384_SHA384 => &ring::signature::ECDSA_P384_SHA384_ASN1,
        SignatureScheme::ED25519 => &ring::signature::ED25519,
        other => {
            tracing::warn!(scheme = ?other, "unsupported handshake signature scheme");
            return Err(rustls::Error::General("unsupported handshake signature scheme".into()));
        }
    };

    let pub_key = UnparsedPublicKey::new(algo, spki.subject_public_key.data);
    pub_key
        .verify(message, &dss.signature())
        .map(|_| HandshakeSignatureValid::assertion())
        .map_err(|_| rustls::Error::General("signature verification failed".into()))
}