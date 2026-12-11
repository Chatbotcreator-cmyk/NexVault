<?php
/**
 * NexVault: re-wrap Nextcloud's two SYSTEM encryption keys (master key and
 * public-share key) from keyFormat "hash2" (PBKDF2 600k rounds, ~1.5 s on a
 * Pi 5) to the still-supported "hash" format (PBKDF2 100k rounds, ~0.25 s).
 *
 * Why this is safe: the master key's password IS the instance `secret` from
 * config.php (48+ random chars, on the same disk), and the share key's is
 * empty, so the round count adds no real protection; it only made every new
 * browser session wait. File contents stay AES-256 encrypted exactly as before.
 *
 * Nothing is written unless the re-wrapped key decrypts back to the identical
 * private key. Run as www-data inside ad_nextcloud:
 *   php /var/www/html/nexvault-fast-keys.php
 * Restore: copy backups/encryption-keys-DATE/files_encryption back into data/.
 */
require '/var/www/html/lib/base.php';
$km    = \OC::$server->get(\OCA\Encryption\KeyManager::class);
$crypt = \OC::$server->get(\OCA\Encryption\Crypto\Crypt::class);
$rc = new ReflectionClass($crypt);
$hashFn = $rc->getMethod('generatePasswordHash'); $hashFn->setAccessible(true);
$encFn  = $rc->getMethod('symmetricEncryptFileContent'); $encFn->setAccessible(true);
$parse  = $rc->getMethod('parseHeader'); $parse->setAccessible(true);

$keys = [
  ['master',   $km->getMasterKeyId(),      $km->getMasterKeyPassword(), $km->getMasterKeyId()],
  ['pubShare', $km->getPublicShareKeyId(), '',                          ''],
];
foreach ($keys as [$label, $id, $pw, $uid]) {
  $old = $km->getSystemPrivateKey($id);
  $fmt = $parse->invoke($crypt, $old)['keyFormat'] ?? '?';
  if ($fmt === 'hash') { echo "$label: already fast (hash)\n"; continue; }
  $t = microtime(true); $plain = $crypt->decryptPrivateKey($old, $pw, $uid); $told = microtime(true) - $t;
  if (!$plain) { echo "$label: could not decrypt current key, left unchanged\n"; exit(1); }
  $hash = $hashFn->invoke($crypt, $pw, $crypt->getCipher(), $uid, 100000);
  $new  = $crypt->generateHeader('hash') . $encFn->invoke($crypt, $plain, $hash, 0, '0');
  $t = microtime(true); $check = $crypt->decryptPrivateKey($new, $pw, $uid); $tnew = microtime(true) - $t;
  if ($check !== $plain) { echo "$label: verification FAILED, left unchanged\n"; exit(1); }
  $km->setSystemPrivateKey($id, $new);
  $back = $crypt->decryptPrivateKey($km->getSystemPrivateKey($id), $pw, $uid);
  if ($back !== $plain) { $km->setSystemPrivateKey($id, $old); echo "$label: read-back FAILED, restored old key\n"; exit(1); }
  printf("%s: %s -> hash, unlock %.2fs -> %.2fs, verified\n", $label, $fmt, $told, $tnew);
}
