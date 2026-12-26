Optional: put here the certificate that identifies your server (.cer, .crt, .pem, or .der).

- Server certificate issued by your own CA: the certificate of the ROOT CA.
- Self-signed server certificate: that same certificate.
- Certificate from a public CA: usually nothing. If WinPE does not trust it, its root certificate.

If there is any certificate here, HTTPS trusts only the certificates in this folder.
Never copy private keys (.pfx, .p12, .key) to the media: the script refuses to continue.
