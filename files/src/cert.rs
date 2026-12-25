use anyhow::{Context, Result};
use rcgen::{CertificateParams, DistinguishedName, DnType, KeyPair};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use sha2::{Digest, Sha256};
use std::fs;
use std::path::Path;

const CERT_DIR: &str = "files-identity";
const CERT_FILE: &str = "cert.pem";
const KEY_FILE: &str = "key.pem";
const FP_FILE: &str = "fingerprint.txt";

/// Generate or load a self-signed certificate for NFS mutual TLS.
#[derive(Clone)]
pub struct NfsIdentity {
    pub cert_pem: String,
    pub key_pem: String,
    pub fingerprint: String, // uppercase hex SHA-256(DER)
}

impl NfsIdentity {
    /// Load existing identity or generate a new one in the given state directory.
    pub fn load_or_create(state_dir: &Path) -> Result<Self> {
        let cert_dir = state_dir.join(CERT_DIR);
        fs::create_dir_all(&cert_dir).context("create cert dir")?;

        let cert_path = cert_dir.join(CERT_FILE);
        let key_path = cert_dir.join(KEY_FILE);
        let fp_path = cert_dir.join(FP_FILE);

        if cert_path.exists() && key_path.exists() && fp_path.exists() {
            let cert_pem = fs::read_to_string(&cert_path).context("read cert")?;
            let key_pem = fs::read_to_string(&key_path).context("read key")?;
            let fingerprint = fs::read_to_string(&fp_path).context("read fingerprint")?.trim().to_string();
            return Ok(Self { cert_pem, key_pem, fingerprint });
        }

        Self::generate(&cert_dir)
    }

    /// Generate a new self-signed certificate.
    fn generate(cert_dir: &Path) -> Result<Self> {
        let mut params = CertificateParams::default();
        params.distinguished_name = DistinguishedName::new();
        params.distinguished_name.push(DnType::CommonName, "smartconnect-nfs");
        params.distinguished_name.push(DnType::OrganizationName, "Lenovo");
        params.distinguished_name.push(DnType::OrganizationalUnitName, "MBG");
        params.distinguished_name.push(DnType::CountryName, "CN");
        params.is_ca = rcgen::IsCa::NoCa;

        let key_pair = KeyPair::generate().context("generate keypair")?;
        let cert = params.self_signed(&key_pair).context("self-sign cert")?;

        let cert_pem = cert.pem();
        let key_pem = key_pair.serialize_pem();

        // Compute SHA-256 fingerprint of DER certificate (uppercase hex)
        let der = cert.der();
        let mut hasher = Sha256::new();
        hasher.update(der);
        let fingerprint = hex::encode_upper(hasher.finalize());

        fs::write(cert_dir.join(CERT_FILE), &cert_pem).context("write cert")?;
        let key_path = cert_dir.join(KEY_FILE);
        fs::write(&key_path, &key_pem).context("write key")?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&key_path, fs::Permissions::from_mode(0o600));
        }
        fs::write(cert_dir.join(FP_FILE), &fingerprint).context("write fingerprint")?;

        Ok(Self { cert_pem, key_pem, fingerprint })
    }

    /// Load certificate and key as rustls config components.
    pub fn into_rustls_parts(self) -> Result<(Vec<CertificateDer<'static>>, PrivateKeyDer<'static>)> {
        let certs = rustls_pemfile::certs(&mut self.cert_pem.as_bytes())
            .context("parse cert")?
            .into_iter()
            .map(CertificateDer::from)
            .collect();
        let mut keys = rustls_pemfile::pkcs8_private_keys(&mut self.key_pem.as_bytes())
            .context("parse key")?;
        anyhow::ensure!(!keys.is_empty(), "no private key found");
        let key_bytes = keys.remove(0);
        let key = PrivateKeyDer::from(PrivatePkcs8KeyDer::from(key_bytes));
        Ok((certs, key))
    }
}

/// Compute uppercase hex SHA-256 fingerprint from DER bytes.
pub fn fingerprint_from_der(der: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(der);
    hex::encode_upper(hasher.finalize())
}