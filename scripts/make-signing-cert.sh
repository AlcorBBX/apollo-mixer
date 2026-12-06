#!/bin/sh
# Один раз создаёт самоподписанный сертификат для подписи кода и кладёт его в связку ключей входа.
# После этого scripts/bundle.sh подписывает им приложение, и designated requirement не меняется
# между сборками: macOS помнит разрешение на микрофон и не спрашивает заново после пересборки.
#
# Использование: scripts/make-signing-cert.sh
#   SIGNING_IDENTITY — имя сертификата (по умолчанию «Apollo Mixer Local Signing»)
#   KEYCHAIN         — связка ключей (по умолчанию связка входа)
#
# Сертификат живёт только на этой машине. Пересоздавать его не нужно: новый сертификат — новое
# требование подписи, и macOS спросит про микрофон ещё раз.
set -eu
NAME="${SIGNING_IDENTITY:-Apollo Mixer Local Signing}"
KEYCHAIN="${KEYCHAIN:-$(security default-keychain -d user | tr -d ' "')}"
OPENSSL=/usr/bin/openssl   # системный LibreSSL: его PKCS#12 без вопросов читает security import

if security find-certificate -c "$NAME" "$KEYCHAIN" >/dev/null 2>&1; then
    echo "Сертификат «$NAME» уже есть в $KEYCHAIN — ничего не делаю."
    security find-identity -p codesigning "$KEYCHAIN" | grep "$NAME" || true
    exit 0
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
CNF

echo "Создаю ключ и сертификат «$NAME» (RSA 2048, 20 лет)…"
"$OPENSSL" req -x509 -newkey rsa:2048 -nodes -days 7300 -sha256 \
    -config "$TMP/cert.cnf" -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
PASS="$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24)"
"$OPENSSL" pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$NAME" \
    -passout "pass:$PASS" -out "$TMP/identity.p12"

echo "Импортирую в $KEYCHAIN (codesign получит доступ к ключу без вопросов)…"
security import "$TMP/identity.p12" -k "$KEYCHAIN" -P "$PASS" -f pkcs12 \
    -T /usr/bin/codesign -T /usr/bin/security

# Доверять сертификату системе не нужно: codesign подписывает и недоверенным, а TCC сверяет
# требование подписи (хэш листового сертификата), а не цепочку доверия.
echo "Готово. Проверка:"
security find-identity -p codesigning "$KEYCHAIN" | grep "$NAME" || true
cat <<'TXT'

Строка выше может заканчиваться на CSSMERR_TP_NOT_TRUSTED — это нормально для самоподписанного.
Если при первой подписи macOS спросит доступ к ключу, введите пароль входа и нажмите
«Разрешить всегда» — иначе обновление из приложения будет каждый раз ждать этот вопрос.
Теперь соберите приложение: scripts/bundle.sh release
TXT
