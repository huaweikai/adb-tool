package proxy

import (
	"crypto/md5"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const DefaultCAID = "default"

// CAInfo describes metadata of a proxy root CA entry.
type CAInfo struct {
	ID                string `json:"id"`
	Name              string `json:"name"`
	CommonName        string `json:"commonName"`
	Organization      string `json:"organization"`
	NotBefore         string `json:"notBefore"`
	NotAfter          string `json:"notAfter"`
	SHA256Fingerprint string `json:"sha256Fingerprint"`
	IsCustom          bool   `json:"isCustom"`
	IsDefault         bool   `json:"isDefault"`
	Active            bool   `json:"active"`
	CreatedAt         int64  `json:"createdAt"`
}

type caRegistryEntry struct {
	ID        string `json:"id"`
	Name      string `json:"name"`
	CreatedAt int64  `json:"createdAt"`
}

type caRegistry struct {
	ActiveID string            `json:"activeId"`
	Entries  []caRegistryEntry `json:"entries"`
}

// CA wraps the root certificate authority for the proxy.
type CA struct {
	rootCert *x509.Certificate
}

// NewCAFromCert creates a new CA wrapper around the provided root certificate.
func NewCAFromCert(cert *x509.Certificate) *CA {
	return &CA{rootCert: cert}
}

// GetCACertPEM returns the PEM-encoded CA certificate.
func (c *CA) GetCACertPEM() []byte {
	if c == nil || c.rootCert == nil {
		return nil
	}
	return pem.EncodeToMemory(&pem.Block{
		Type:  "CERTIFICATE",
		Bytes: c.rootCert.Raw,
	})
}

// GetCACertDER returns the raw DER bytes of the CA certificate.
func (c *CA) GetCACertDER() []byte {
	if c == nil || c.rootCert == nil {
		return nil
	}
	return c.rootCert.Raw
}

// SHA256Hex returns the uppercase hex-encoded SHA-256 fingerprint of the CA certificate.
func (c *CA) SHA256Hex() string {
	if c == nil || c.rootCert == nil {
		return ""
	}
	sum := sha256.Sum256(c.rootCert.Raw)
	return strings.ToUpper(hex.EncodeToString(sum[:]))
}

// SubjectHashOld returns the 8-character lowercase hex OpenSSL subject_hash_old
// (X509_NAME_hash_old: first 4 bytes of MD5(RawSubject) as little-endian uint32),
// which Android uses as the filename stem (<hash>.0) in system and user CA stores.
func (c *CA) SubjectHashOld() string {
	if c == nil || c.rootCert == nil || len(c.rootCert.RawSubject) == 0 {
		return ""
	}
	sum := md5.Sum(c.rootCert.RawSubject)
	val := binary.LittleEndian.Uint32(sum[:4])
	return fmt.Sprintf("%08x", val)
}

// Info returns human-readable metadata for the root certificate.
func (c *CA) Info(isCustom bool) *CAInfo {
	id := DefaultCAID
	name := "Default CA"
	if isCustom {
		id = "custom"
		name = "Custom CA"
	}
	return c.InfoWithMeta(id, name, isCustom, true, 0)
}

// InfoWithMeta returns full metadata for a CA registry entry.
func (c *CA) InfoWithMeta(id, name string, isCustom, active bool, createdAt int64) *CAInfo {
	info := &CAInfo{
		ID:        id,
		Name:      name,
		IsCustom:  isCustom,
		IsDefault: !isCustom,
		Active:    active,
		CreatedAt: createdAt,
	}
	if c == nil || c.rootCert == nil {
		return info
	}
	sum := sha256.Sum256(c.rootCert.Raw)
	info.SHA256Fingerprint = strings.ToUpper(hex.EncodeToString(sum[:]))
	info.CommonName = c.rootCert.Subject.CommonName
	if len(c.rootCert.Subject.Organization) > 0 {
		info.Organization = strings.Join(c.rootCert.Subject.Organization, ", ")
	}
	info.NotBefore = c.rootCert.NotBefore.UTC().Format("2006-01-02")
	info.NotAfter = c.rootCert.NotAfter.UTC().Format("2006-01-02")
	if info.Name == "" {
		if info.CommonName != "" {
			info.Name = info.CommonName
		} else if isCustom {
			info.Name = "Custom CA"
		} else {
			info.Name = "Default CA"
		}
	}
	return info
}

func loadCertFromCADir(dir string) (*CA, error) {
	data, err := os.ReadFile(filepath.Join(dir, "mitmproxy-ca.pem"))
	if err != nil {
		return nil, err
	}
	rest := data
	for {
		var blk *pem.Block
		blk, rest = pem.Decode(rest)
		if blk == nil {
			break
		}
		if strings.ToUpper(blk.Type) == "CERTIFICATE" {
			cert, err := x509.ParseCertificate(blk.Bytes)
			if err != nil {
				return nil, err
			}
			return NewCAFromCert(cert), nil
		}
	}
	return nil, errors.New("no CERTIFICATE block in mitmproxy-ca.pem")
}

func loadCARegistry(path string) caRegistry {
	reg := caRegistry{ActiveID: DefaultCAID}
	data, err := os.ReadFile(path)
	if err != nil {
		return reg
	}
	if err := json.Unmarshal(data, &reg); err != nil {
		return caRegistry{ActiveID: DefaultCAID}
	}
	if reg.ActiveID == "" {
		reg.ActiveID = DefaultCAID
	}
	return reg
}

func saveCARegistry(path string, reg caRegistry) error {
	data, err := json.MarshalIndent(reg, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, data, 0600)
}

func newCAID() string {
	return fmt.Sprintf("ca_%d", time.Now().UnixNano())
}

// parseCustomCA validates a user-supplied CA cert + RSA private key (either separate or combined PEM)
// and returns normalized PKCS#8 private key PEM, certificate PEM, and parsed x509.Certificate.
func parseCustomCA(certPEM, keyPEM []byte) (normalizedKeyPEM []byte, normalizedCertPEM []byte, parsedCert *x509.Certificate, err error) {
	combined := make([]byte, 0, len(certPEM)+len(keyPEM)+2)
	combined = append(combined, certPEM...)
	combined = append(combined, '\n')
	combined = append(combined, keyPEM...)

	var certBlock *pem.Block
	var keyBlock *pem.Block
	rest := combined
	for {
		var blk *pem.Block
		blk, rest = pem.Decode(rest)
		if blk == nil {
			break
		}
		upperType := strings.ToUpper(blk.Type)
		switch {
		case upperType == "CERTIFICATE" && certBlock == nil:
			certBlock = blk
		case strings.Contains(upperType, "PRIVATE KEY") && keyBlock == nil:
			keyBlock = blk
		}
	}

	if certBlock == nil {
		return nil, nil, nil, errors.New("no PEM CERTIFICATE block found")
	}
	if keyBlock == nil {
		return nil, nil, nil, errors.New("no PEM PRIVATE KEY block found (please provide both .crt and .key, or a combined .pem)")
	}

	cert, err := x509.ParseCertificate(certBlock.Bytes)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("invalid X.509 certificate: %w", err)
	}
	if !cert.IsCA {
		return nil, nil, nil, errors.New("certificate is not a CA certificate (BasicConstraints IsCA=false)")
	}

	var rsaKey *rsa.PrivateKey
	if k, err := x509.ParsePKCS8PrivateKey(keyBlock.Bytes); err == nil {
		rk, ok := k.(*rsa.PrivateKey)
		if !ok {
			return nil, nil, nil, errors.New("only RSA private keys are supported by the proxy CA engine")
		}
		rsaKey = rk
	} else if rk, err2 := x509.ParsePKCS1PrivateKey(keyBlock.Bytes); err2 == nil {
		rsaKey = rk
	} else {
		return nil, nil, nil, fmt.Errorf("failed to parse RSA private key (PKCS#8/PKCS#1): %w", err)
	}

	pkcs8Bytes, err := x509.MarshalPKCS8PrivateKey(rsaKey)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("marshal private key: %w", err)
	}
	normalizedKeyPEM = pem.EncodeToMemory(&pem.Block{
		Type:  "PRIVATE KEY",
		Bytes: pkcs8Bytes,
	})
	normalizedCertPEM = pem.EncodeToMemory(&pem.Block{
		Type:  "CERTIFICATE",
		Bytes: cert.Raw,
	})

	if _, err := tls.X509KeyPair(normalizedCertPEM, normalizedKeyPEM); err != nil {
		return nil, nil, nil, fmt.Errorf("certificate and private key do not match: %w", err)
	}

	return normalizedKeyPEM, normalizedCertPEM, cert, nil
}
