# #0008 Qualys SSL Labs flags TLS 1.2 CBC and CAMELLIA ciphers as WEAK when ssl_ciphers is omitted in Nginx

- 2026-12-04T14:45:10Z `issue`: Qualys SSL Labs flags TLS 1.2 CBC and CAMELLIA ciphers as WEAK when ssl_ciphers is omitted in Nginx [infra/nginx/main.prod.conf]
- 2026-12-04T14:45:10Z `fix`: Configured Mozilla Intermediate AEAD-only TLS 1.2 ssl_ciphers (ECDHE AES-GCM + CHACHA20-POLY1305) in infra/nginx/main.prod.conf and nginx/main.conf [infra/nginx/main.prod.conf]
