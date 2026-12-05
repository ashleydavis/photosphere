const std = @import("std");
const utils = @import("utils-zig");
const encryption = @import("encryption-zig");
const fixtures = @import("fixtures.zig");

const openssl = @import("openssl");

const crypto = encryption.node_crypto;

//
// Decodes a hex string at compile time.
//
fn hex(comptime text: []const u8) [text.len / 2]u8 {
    var bytes: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, text) catch unreachable;
    return bytes;
}

//
// NIST SP 800-38A F.2.5 CBC-AES256 key.
//
const nist_key = hex("603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4");

//
// NIST SP 800-38A F.2.5 CBC-AES256 IV.
//
const nist_iv = hex("000102030405060708090a0b0c0d0e0f");

//
// NIST SP 800-38A F.2.5 CBC-AES256 plaintext.
//
const nist_plaintext = hex("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e5130c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710");

//
// NIST SP 800-38A F.2.5 CBC-AES256 ciphertext.
//
const nist_ciphertext = hex("f58c4c04d6e5f1ba779eabfb5f7bfbd69cfc4e967edb808d679f777bc6702c7d39f23369a9d9bacfa530e26304231461b2eb05e2c39be9fcda6c19078c6a9d1b");

//
// Opens a read-only libcrypto memory BIO over text.
//
fn openBio(text: []const u8) !*openssl.BIO {
    return openssl.BIO_new_mem_buf(text.ptr, @intCast(text.len)) orelse error.TestUnexpectedResult;
}

//
// Copies what was written to a libcrypto memory BIO.
//
fn bioContents(allocator: std.mem.Allocator, bio: *openssl.BIO) ![]u8 {
    var contents: [*c]const u8 = null;
    var length: usize = 0;
    try std.testing.expectEqual(@as(c_int, 1), openssl.BIO_mem_contents(bio, &contents, &length));
    return allocator.dupe(u8, contents[0..length]);
}

//
// Rewrites an SPKI public key PEM as a PKCS#1 "RSA PUBLIC KEY" PEM, with libcrypto.
//
fn toPkcs1PublicKeyPem(allocator: std.mem.Allocator, spkiPem: []const u8) ![]u8 {
    const input = try openBio(spkiPem);
    defer _ = openssl.BIO_free(input);
    const rsaKey = openssl.PEM_read_bio_RSA_PUBKEY(input, null, null, null) orelse {
        return error.TestUnexpectedResult;
    };
    defer openssl.RSA_free(rsaKey);
    const output = openssl.BIO_new(openssl.BIO_s_mem()) orelse {
        return error.TestUnexpectedResult;
    };
    defer _ = openssl.BIO_free(output);
    try std.testing.expectEqual(@as(c_int, 1), openssl.PEM_write_bio_RSAPublicKey(output, rsaKey));
    return bioContents(allocator, output);
}

//
// Rewrites a PKCS#8 private key PEM as a PKCS#1 "RSA PRIVATE KEY" PEM, with libcrypto.
//
fn toPkcs1PrivateKeyPem(allocator: std.mem.Allocator, pkcs8Pem: []const u8) ![]u8 {
    const input = try openBio(pkcs8Pem);
    defer _ = openssl.BIO_free(input);
    const rsaKey = openssl.PEM_read_bio_RSAPrivateKey(input, null, null, null) orelse {
        return error.TestUnexpectedResult;
    };
    defer openssl.RSA_free(rsaKey);
    const output = openssl.BIO_new(openssl.BIO_s_mem()) orelse {
        return error.TestUnexpectedResult;
    };
    defer _ = openssl.BIO_free(output);
    try std.testing.expectEqual(@as(c_int, 1), openssl.PEM_write_bio_RSAPrivateKey(output, rsaKey, null, null, 0, null, null));
    return bioContents(allocator, output);
}

//
// Encrypts data in one go with a fresh AES-256-CBC cipher.
//
fn encryptAll(allocator: std.mem.Allocator, key: []const u8, iv: []const u8, data: []const u8) ![]u8 {
    var cipher = try crypto.createCipheriv("aes-256-cbc", key, iv);
    const updated = try cipher.update(allocator, data);
    defer allocator.free(updated);
    const finalized = try cipher.final(allocator);
    defer allocator.free(finalized);
    return std.mem.concat(allocator, u8, &.{
        updated,
        finalized,
    });
}

test "createPrivateKey and exportPrivateKey reproduce the fixture PKCS#8 PEM" {
    const allocator = std.testing.allocator;
    const privateKeyPem = try fixtures.readFixture(allocator, "ts-private.pem");
    defer allocator.free(privateKeyPem);
    const privateKey = try crypto.createPrivateKey(allocator, privateKeyPem);
    defer privateKey.destroy(allocator);
    const exported = try crypto.exportPrivateKey(allocator, privateKey, .pem);
    defer allocator.free(exported);
    try std.testing.expectEqualStrings(privateKeyPem, exported);
}

test "createPublicKey accepts SPKI, PKCS#1 and private key PEMs" {
    const allocator = std.testing.allocator;
    const publicKeyPem = try fixtures.readFixture(allocator, "ts-public.pem");
    defer allocator.free(publicKeyPem);
    const privateKeyPem = try fixtures.readFixture(allocator, "ts-private.pem");
    defer allocator.free(privateKeyPem);
    const fromSpki = try crypto.createPublicKey(allocator, publicKeyPem);
    defer fromSpki.destroy(allocator);
    const exportedSpki = try crypto.exportPublicKey(allocator, fromSpki, .pem);
    defer allocator.free(exportedSpki);
    try std.testing.expectEqualStrings(publicKeyPem, exportedSpki);
    const fromPrivate = try crypto.createPublicKey(allocator, privateKeyPem);
    defer fromPrivate.destroy(allocator);
    const exportedPrivate = try crypto.exportPublicKey(allocator, fromPrivate, .pem);
    defer allocator.free(exportedPrivate);
    try std.testing.expectEqualStrings(publicKeyPem, exportedPrivate);

    const pkcs1Pem = try toPkcs1PublicKeyPem(allocator, publicKeyPem);
    defer allocator.free(pkcs1Pem);
    try std.testing.expect(std.mem.startsWith(u8, pkcs1Pem, "-----BEGIN RSA PUBLIC KEY-----\n"));
    const fromPkcs1 = try crypto.createPublicKey(allocator, pkcs1Pem);
    defer fromPkcs1.destroy(allocator);
    const exportedPkcs1 = try crypto.exportPublicKey(allocator, fromPkcs1, .pem);
    defer allocator.free(exportedPkcs1);
    try std.testing.expectEqualStrings(publicKeyPem, exportedPkcs1);
}

test "createPrivateKey accepts a PKCS#1 RSA PRIVATE KEY PEM" {
    const allocator = std.testing.allocator;
    const privateKeyPem = try fixtures.readFixture(allocator, "ts-private.pem");
    defer allocator.free(privateKeyPem);
    const pkcs1Pem = try toPkcs1PrivateKeyPem(allocator, privateKeyPem);
    defer allocator.free(pkcs1Pem);
    try std.testing.expect(std.mem.startsWith(u8, pkcs1Pem, "-----BEGIN RSA PRIVATE KEY-----\n"));
    const fromPkcs1 = try crypto.createPrivateKey(allocator, pkcs1Pem);
    defer fromPkcs1.destroy(allocator);
    const exported = try crypto.exportPrivateKey(allocator, fromPkcs1, .pem);
    defer allocator.free(exported);
    try std.testing.expectEqualStrings(privateKeyPem, exported);
}

test "createPrivateKey throws the Node decoder error for invalid input" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.Thrown, crypto.createPrivateKey(allocator, "garbage"));
    try std.testing.expectEqualStrings("error:1E08010C:DECODER routines::unsupported", utils.errors.lastErrorMessage());
    const publicKeyPem = try fixtures.readFixture(allocator, "ts-public.pem");
    defer allocator.free(publicKeyPem);
    try std.testing.expectError(error.Thrown, crypto.createPrivateKey(allocator, publicKeyPem));
    try std.testing.expectError(error.Thrown, crypto.createPublicKey(allocator, "-----BEGIN PUBLIC KEY-----\nAAAA\n-----END PUBLIC KEY-----\n"));
}

test "createCipheriv and createDecipheriv round-trip and validate their arguments" {
    const allocator = std.testing.allocator;
    var key: [32]u8 = undefined;
    crypto.randomBytes(std.testing.io, &key);
    var iv: [16]u8 = undefined;
    crypto.randomBytes(std.testing.io, &iv);
    var cipher = try crypto.createCipheriv("aes-256-cbc", &key, &iv);
    const cipherUpdated = try cipher.update(allocator, "hello world");
    defer allocator.free(cipherUpdated);
    const cipherFinalized = try cipher.final(allocator);
    defer allocator.free(cipherFinalized);
    const encrypted = try std.mem.concat(allocator, u8, &.{ cipherUpdated, cipherFinalized });
    defer allocator.free(encrypted);
    try std.testing.expectEqual(@as(usize, 16), encrypted.len);
    var decipher = try crypto.createDecipheriv("aes-256-cbc", &key, &iv);
    const decipherUpdated = try decipher.update(allocator, encrypted);
    defer allocator.free(decipherUpdated);
    const decipherFinalized = try decipher.final(allocator);
    defer allocator.free(decipherFinalized);
    const decrypted = try std.mem.concat(allocator, u8, &.{ decipherUpdated, decipherFinalized });
    defer allocator.free(decrypted);
    try std.testing.expectEqualStrings("hello world", decrypted);

    try std.testing.expectError(error.Thrown, crypto.createCipheriv("aes-256-cbc", key[0..16], &iv));
    try std.testing.expectEqualStrings("Invalid key length", utils.errors.lastErrorMessage());
    try std.testing.expectError(error.Thrown, crypto.createDecipheriv("aes-256-cbc", &key, iv[0..8]));
    try std.testing.expectEqualStrings("Invalid initialization vector", utils.errors.lastErrorMessage());
    try std.testing.expectError(error.Thrown, crypto.createDecipheriv("aes-128-cbc", &key, &iv));

    var truncated = try crypto.createDecipheriv("aes-256-cbc", &key, &iv);
    const truncatedUpdated = try truncated.update(allocator, encrypted[0..10]);
    defer allocator.free(truncatedUpdated);
    try std.testing.expectError(error.Thrown, truncated.final(allocator));
    try std.testing.expectEqualStrings("error:1C80006B:Provider routines::wrong final block length", utils.errors.lastErrorMessage());
}

test "publicEncrypt and privateDecrypt use OAEP and report Node errors" {
    const allocator = std.testing.allocator;
    const privateKeyFixture = try fixtures.readFixture(allocator, "ts-private.pem");
    defer allocator.free(privateKeyFixture);
    const privateKey = try crypto.createPrivateKey(allocator, privateKeyFixture);
    defer privateKey.destroy(allocator);
    const otherKeyFixture = try fixtures.readFixture(allocator, "ts2-private.pem");
    defer allocator.free(otherKeyFixture);
    const otherKey = try crypto.createPrivateKey(allocator, otherKeyFixture);
    defer otherKey.destroy(allocator);
    const publicKey = crypto.createPublicKeyFromPrivateKey(privateKey);
    const encrypted = try crypto.publicEncrypt(allocator, std.testing.io, publicKey, "aes key");
    defer allocator.free(encrypted);
    const decrypted = try crypto.privateDecrypt(allocator, privateKey, encrypted);
    defer allocator.free(decrypted);
    try std.testing.expectEqualStrings("aes key", decrypted);
    try std.testing.expectError(error.Thrown, crypto.privateDecrypt(allocator, otherKey, encrypted));
    try std.testing.expect(std.mem.startsWith(u8, utils.errors.lastErrorMessage(), "error:020000"));
    try std.testing.expectError(error.Thrown, crypto.privateDecrypt(allocator, privateKey, "short"));
    try std.testing.expectEqualStrings("error:02000079:rsa routines::oaep decoding error", utils.errors.lastErrorMessage());
    try std.testing.expectError(error.Thrown, crypto.privateDecrypt(allocator, privateKey, &([_]u8{1} ** 513)));
    try std.testing.expectEqualStrings("error:0200006C:rsa routines::data greater than mod len", utils.errors.lastErrorMessage());
    try std.testing.expectError(error.Thrown, crypto.publicEncrypt(allocator, std.testing.io, publicKey, &([_]u8{0} ** 471)));
    try std.testing.expectEqualStrings("error:0200006E:rsa routines::data too large for key size", utils.errors.lastErrorMessage());
}

test "createPublicKey accepts CRLF line endings and text around the PEM block" {
    const allocator = std.testing.allocator;
    const publicKeyPem = try fixtures.readFixture(allocator, "ts-public.pem");
    defer allocator.free(publicKeyPem);
    const crlfPem = try std.mem.replaceOwned(u8, allocator, publicKeyPem, "\n", "\r\n");
    defer allocator.free(crlfPem);
    const surrounded = try std.mem.concat(allocator, u8, &.{
        "junk before\r\n",
        crlfPem,
        "junk after\r\n",
    });
    defer allocator.free(surrounded);
    const publicKey = try crypto.createPublicKey(allocator, surrounded);
    defer publicKey.destroy(allocator);
    const exported = try crypto.exportPublicKey(allocator, publicKey, .pem);
    defer allocator.free(exported);
    try std.testing.expectEqualStrings(publicKeyPem, exported);
}

test "generateKeyPairSync creates an RSA key with the requested modulus length and exponent 65537" {
    const allocator = std.testing.allocator;
    const generated = try crypto.generateKeyPairSync(allocator, std.testing.io, 4096);
    defer generated.deinit(allocator);
    try std.testing.expect(std.mem.startsWith(u8, generated.publicKey, "-----BEGIN PUBLIC KEY-----\n"));
    try std.testing.expect(std.mem.startsWith(u8, generated.privateKey, "-----BEGIN PRIVATE KEY-----\n"));

    const input = try openBio(generated.publicKey);
    defer _ = openssl.BIO_free(input);
    const rsaKey = openssl.PEM_read_bio_RSA_PUBKEY(input, null, null, null) orelse {
        return error.TestUnexpectedResult;
    };
    defer openssl.RSA_free(rsaKey);
    try std.testing.expectEqual(@as(c_uint, 4096), openssl.RSA_bits(rsaKey));
    try std.testing.expectEqual(@as(u64, 65537), openssl.BN_get_word(openssl.RSA_get0_e(rsaKey)));

    const privateKey = try crypto.createPrivateKey(allocator, generated.privateKey);
    defer privateKey.destroy(allocator);
    const exportedPrivate = try crypto.exportPrivateKey(allocator, privateKey, .pem);
    defer allocator.free(exportedPrivate);
    try std.testing.expectEqualStrings(generated.privateKey, exportedPrivate);
    const exportedPublic = try crypto.exportPublicKey(allocator, crypto.createPublicKeyFromPrivateKey(privateKey), .pem);
    defer allocator.free(exportedPublic);
    try std.testing.expectEqualStrings(generated.publicKey, exportedPublic);
    const publicKey = try crypto.createPublicKey(allocator, generated.publicKey);
    defer publicKey.destroy(allocator);
    try std.testing.expectEqual(@as(usize, 512), publicKey.modulusLength());
    const encrypted = try crypto.publicEncrypt(allocator, std.testing.io, publicKey, "0123456789abcdef0123456789abcdef");
    defer allocator.free(encrypted);
    try std.testing.expectEqual(@as(usize, 512), encrypted.len);
    const decrypted = try crypto.privateDecrypt(allocator, privateKey, encrypted);
    defer allocator.free(decrypted);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", decrypted);
}

test "privateDecrypt decrypts the AES key of the fixture wrapped with publicEncrypt" {
    const allocator = std.testing.allocator;
    const privateKeyFixture = try fixtures.readFixture(allocator, "ts-private.pem");
    defer allocator.free(privateKeyFixture);
    const privateKey = try crypto.createPrivateKey(allocator, privateKeyFixture);
    defer privateKey.destroy(allocator);
    const encrypted = try fixtures.readFixture(allocator, "new-17.bin");
    defer allocator.free(encrypted);
    const key = try crypto.privateDecrypt(allocator, privateKey, encrypted[44 .. 44 + 512]);
    defer allocator.free(key);
    try std.testing.expectEqual(@as(usize, 32), key.len);

    // The unwrapped key and the IV that follows the wrapped key decrypt the file's ciphertext to the fixture plaintext.
    var decipher = try crypto.createDecipheriv("aes-256-cbc", key, encrypted[44 + 512 .. 44 + 512 + 16]);
    const updated = try decipher.update(allocator, encrypted[44 + 512 + 16 ..]);
    defer allocator.free(updated);
    const finalized = try decipher.final(allocator);
    defer allocator.free(finalized);
    const decrypted = try std.mem.concat(allocator, u8, &.{ updated, finalized });
    defer allocator.free(decrypted);
    const plain = try fixtures.readFixture(allocator, "plain-17.bin");
    defer allocator.free(plain);
    try std.testing.expectEqualSlices(u8, plain, decrypted);
}

test "publicEncrypt output is randomized, takes up to k - 42 bytes and decrypts with the matching key only" {
    const allocator = std.testing.allocator;
    const privateKeyFixture = try fixtures.readFixture(allocator, "ts-private.pem");
    defer allocator.free(privateKeyFixture);
    const privateKey = try crypto.createPrivateKey(allocator, privateKeyFixture);
    defer privateKey.destroy(allocator);
    const publicKey = crypto.createPublicKeyFromPrivateKey(privateKey);
    const first = try crypto.publicEncrypt(allocator, std.testing.io, publicKey, "secret");
    defer allocator.free(first);
    const second = try crypto.publicEncrypt(allocator, std.testing.io, publicKey, "secret");
    defer allocator.free(second);
    try std.testing.expect(!std.mem.eql(u8, first, second));
    const firstDecrypted = try crypto.privateDecrypt(allocator, privateKey, first);
    defer allocator.free(firstDecrypted);
    try std.testing.expectEqualStrings("secret", firstDecrypted);
    const secondDecrypted = try crypto.privateDecrypt(allocator, privateKey, second);
    defer allocator.free(secondDecrypted);
    try std.testing.expectEqualStrings("secret", secondDecrypted);

    const longest = try allocator.alloc(u8, 470);
    defer allocator.free(longest);
    @memset(longest, 0x5a);
    const ciphertext = try crypto.publicEncrypt(allocator, std.testing.io, publicKey, longest);
    defer allocator.free(ciphertext);
    const longestDecrypted = try crypto.privateDecrypt(allocator, privateKey, ciphertext);
    defer allocator.free(longestDecrypted);
    try std.testing.expectEqualSlices(u8, longest, longestDecrypted);
}

test "privateDecrypt reports the Node error for a ciphertext not smaller than the modulus" {
    const allocator = std.testing.allocator;
    const privateKeyFixture = try fixtures.readFixture(allocator, "ts-private.pem");
    defer allocator.free(privateKeyFixture);
    const privateKey = try crypto.createPrivateKey(allocator, privateKeyFixture);
    defer privateKey.destroy(allocator);
    try std.testing.expectError(error.Thrown, crypto.privateDecrypt(allocator, privateKey, &([_]u8{0xff} ** 512)));
    try std.testing.expectEqualStrings("error:02000084:rsa routines::data too large for modulus", utils.errors.lastErrorMessage());
}

test "createCipheriv matches the NIST CBC-AES256 vectors and adds a full padding block" {
    const allocator = std.testing.allocator;
    var cipher = try crypto.createCipheriv("aes-256-cbc", &nist_key, &nist_iv);
    const first = try cipher.update(allocator, nist_plaintext[0..5]);
    defer allocator.free(first);
    const second = try cipher.update(allocator, nist_plaintext[5..]);
    defer allocator.free(second);
    const finalized = try cipher.final(allocator);
    defer allocator.free(finalized);
    const encrypted = try std.mem.concat(allocator, u8, &.{ first, second, finalized });
    defer allocator.free(encrypted);
    try std.testing.expectEqual(@as(usize, 80), encrypted.len);
    try std.testing.expectEqualSlices(u8, &nist_ciphertext, encrypted[0..64]);
}

test "createDecipheriv decrypts and removes the padding for every split point" {
    const allocator = std.testing.allocator;
    const encrypted = try encryptAll(allocator, &nist_key, &nist_iv, nist_plaintext[0..37]);
    defer allocator.free(encrypted);
    try std.testing.expectEqual(@as(usize, 48), encrypted.len);
    var split: usize = 0;
    while (split <= encrypted.len) : (split += 1) {
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(allocator);
        var decipher = try crypto.createDecipheriv("aes-256-cbc", &nist_key, &nist_iv);
        try decipher.updateInto(allocator, &output, encrypted[0..split]);
        try decipher.updateInto(allocator, &output, encrypted[split..]);
        try decipher.finalInto(allocator, &output);
        try std.testing.expectEqualSlices(u8, nist_plaintext[0..37], output.items);
    }
}

test "createCipheriv pads empty input to one block" {
    const allocator = std.testing.allocator;
    const encrypted = try encryptAll(allocator, &nist_key, &nist_iv, "");
    defer allocator.free(encrypted);
    try std.testing.expectEqual(@as(usize, 16), encrypted.len);
    var decipher = try crypto.createDecipheriv("aes-256-cbc", &nist_key, &nist_iv);
    const updated = try decipher.update(allocator, encrypted);
    defer allocator.free(updated);
    const finalized = try decipher.final(allocator);
    defer allocator.free(finalized);
    const decrypted = try std.mem.concat(allocator, u8, &.{ updated, finalized });
    defer allocator.free(decrypted);
    try std.testing.expectEqual(@as(usize, 0), decrypted.len);
}

test "createDecipheriv reports the Node bad decrypt error for a wrong key" {
    const allocator = std.testing.allocator;
    const encrypted = try encryptAll(allocator, &nist_key, &nist_iv, "some text");
    defer allocator.free(encrypted);
    var wrongKey = nist_key;
    wrongKey[0] ^= 0xff;
    var badDecryptFound = false;
    var attempt: u8 = 0;
    while (attempt < 8) : (attempt += 1) {
        wrongKey[1] = attempt;
        var decipher = try crypto.createDecipheriv("aes-256-cbc", &wrongKey, &nist_iv);
        const updated = try decipher.update(allocator, encrypted);
        defer allocator.free(updated);
        if (decipher.final(allocator)) |finalized| {
            allocator.free(finalized);
            continue;
        }
        else |err| {
            try std.testing.expectEqual(error.Thrown, err);
            try std.testing.expectEqualStrings("error:1C800064:Provider routines::bad decrypt", utils.errors.lastErrorMessage());
            badDecryptFound = true;
        }
    }
    try std.testing.expect(badDecryptFound);
}

test "a cipher refuses update and final after final or deinit, like Node" {
    const allocator = std.testing.allocator;
    var cipher = try crypto.createCipheriv("aes-256-cbc", &nist_key, &nist_iv);
    const finalized = try cipher.final(allocator);
    defer allocator.free(finalized);
    try std.testing.expectError(error.Thrown, cipher.update(allocator, "more"));
    try std.testing.expectEqualStrings("Invalid state for operation update", utils.errors.lastErrorMessage());
    try std.testing.expectError(error.Thrown, cipher.final(allocator));
    try std.testing.expectEqualStrings("Invalid state for operation final", utils.errors.lastErrorMessage());
    cipher.deinit();

    var abandoned = try crypto.createCipheriv("aes-256-cbc", &nist_key, &nist_iv);
    const abandonedUpdate = try abandoned.update(allocator, "partial");
    defer allocator.free(abandonedUpdate);
    abandoned.deinit();
    try std.testing.expectError(error.Thrown, abandoned.final(allocator));
    try std.testing.expectEqualStrings("Invalid state for operation final", utils.errors.lastErrorMessage());

    var decipher = try crypto.createDecipheriv("aes-256-cbc", &nist_key, &nist_iv);
    decipher.deinit();
    try std.testing.expectError(error.Thrown, decipher.update(allocator, &nist_ciphertext));
    try std.testing.expectEqualStrings("Invalid state for operation update", utils.errors.lastErrorMessage());
}

test "createSign signs with RSA PKCS#1 v1.5 and SHA-256 like openssl dgst -sha256 -sign" {
    const allocator = std.testing.allocator;
    const privateKeyPem = try fixtures.readFixture(allocator, "ts-private.pem");
    defer allocator.free(privateKeyPem);

    // `printf 'photosphere' | openssl dgst -sha256 -sign ts-private.pem` (PKCS#1 v1.5 signatures are deterministic).
    const expected = hex("09a9e9ab88528897d91377f3e99d3c24510e8f4e261823f35c04f13451bf50708bcc016d9913037f99ac13c70dba7e81ce7ffb89c950f61f6dfa68dc08259ceead07660b8b9c84d584d75506d7918bb62c33e7786f5082711387c2729c2ad0c396db58cf88978ddb0c570df39a866a7c1264a57c360cb4010005a4764ce8c90edd755505225ef7ffcfffc0efa49e3d2ddb2563e21e7360ece9cc40d6b2577b4a51d8d347f198d770a629eaaba2758f83258a68c1f98e6ef265c4e9821e3a9ac9d8ab8190ab920ca9bcdeb66a75e74921b7297ec90e240a620143f34dc50f844bf1f6c72b1788fb244cf95967a859a18ace0e6659898c391a98d05473a433aa7518c6e7e7bb6298131c75b55ba4a7e93ebeb9911bfe8d0ea0a264003d3968a75c1e7a61fc84fa59006cb4281d3e2ce505b763816ae636d896b5b352961ceb00bb5c4941307e045ac93f3727e2497ee929d83a5dc7931c72e4bec12f8fb7dd0e3e5a44a063a2f6f6f4ce69d784aba8b53ad31e35a731b43de715b71f3a076aa6c8ab98f3c7adce0aaf3b346e0210b9a99acdd80fb2fe15729cad3d4744ebcf1bb50287f1bf90ba0b14ef9530677f46e1fa66662f2a3b9c857ba6985acecde12ca367c18db560c0bb065767d3be725341f63a49040f30ebb8b71291b05a40b52aa97218f2c4a69f4b8f472b4252b23c2a0221d0af9d9dda69f1ee23ffbd36ff4ab4");

    var signer = try crypto.createSign(allocator, "SHA256");
    defer signer.deinit();
    try signer.update("photo");
    try signer.update("sphere");
    const signature = try signer.sign(allocator, privateKeyPem);
    defer allocator.free(signature);
    try std.testing.expectEqualSlices(u8, &expected, signature);
}

//
// A P-256 private key (PKCS#8 PEM, `openssl ecparam -name prime256v1 -genkey | openssl pkcs8 -topk8 -nocrypt`).
//
const ec_private_key_pem =
    \\-----BEGIN PRIVATE KEY-----
    \\MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgnJ6anRlLcE4DiWDj
    \\++fvm50AJIy8DwQAxeh5rNwAKE+hRANCAARoL0/2xCrSD/x9w7j8sJA9nL1zaS4R
    \\i7jXZybRj2u9PIgWJxdTw3oEth9cw3qMOK5QEMXVz/FSh/j9KywWLfuX
    \\-----END PRIVATE KEY-----
    \\
;

//
// A P-256 public key (SPKI PEM, `openssl ec -pubout`).
//
const ec_public_key_pem =
    \\-----BEGIN PUBLIC KEY-----
    \\MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEAiRKUnW1bmIeZtD+Nb4siTA8UDVa
    \\fEoGV1ZfOEE5HtzeOIDY/akxXWy84h57dP6s1uJEhtl9MTZgjfmUD43Xgg==
    \\-----END PUBLIC KEY-----
    \\
;

//
// A P-256 private key encrypted with the passphrase "secret" (`openssl pkcs8 -topk8 -v2 aes-256-cbc`).
//
const encrypted_private_key_pem =
    \\-----BEGIN ENCRYPTED PRIVATE KEY-----
    \\MIHsMFcGCSqGSIb3DQEFDTBKMCkGCSqGSIb3DQEFDDAcBAg5c3o3nWN7ngICCAAw
    \\DAYIKoZIhvcNAgkFADAdBglghkgBZQMEASoEEPQEVgjBNukuDD4QgYQf2xwEgZAV
    \\sjDmINtJUhxznf7cKWtbYYlj1aQFPjMg8qYX5zua3QPjbuSO+FMi2cdBGYKWj9ix
    \\0FRbHPNFBGqs7p3CEgKSg4eD207TCyTbmjvU61jDgKs+6xqI7G0lL8vkhixdbLqX
    \\eopJwLEhIsWHIqBJyJEm6piEGNoWsaMKpZTNLkxoZPKCXHAeNCBKtGCFcEfoR18=
    \\-----END ENCRYPTED PRIVATE KEY-----
    \\
;

test "createPrivateKey and createPublicKey accept keys that are not RSA, which publicEncrypt and privateDecrypt refuse as Node does" {
    const allocator = std.testing.allocator;
    const privateKey = try crypto.createPrivateKey(allocator, ec_private_key_pem);
    defer privateKey.destroy(allocator);
    const publicKey = try crypto.createPublicKey(allocator, ec_public_key_pem);
    defer publicKey.destroy(allocator);

    // The keys keep their DER, as Node's KeyObject does.
    const privateBody = try pemBody(allocator, ec_private_key_pem);
    defer allocator.free(privateBody);
    const privateDer = try crypto.exportPrivateKey(allocator, privateKey, .der);
    defer allocator.free(privateDer);
    try std.testing.expectEqualSlices(u8, privateBody, privateDer);
    const publicBody = try pemBody(allocator, ec_public_key_pem);
    defer allocator.free(publicBody);
    const publicDer = try crypto.exportPublicKey(allocator, publicKey, .der);
    defer allocator.free(publicDer);
    try std.testing.expectEqualSlices(u8, publicBody, publicDer);

    // Node (OpenSSL 3) refuses RSA-OAEP with an EC key, and the length of the ciphertext is not looked at first.
    try std.testing.expectError(error.Thrown, crypto.publicEncrypt(allocator, std.testing.io, publicKey, "x"));
    try std.testing.expectEqualStrings("error:03000096:digital envelope routines::operation not supported for this keytype", utils.errors.lastErrorMessage());
    try std.testing.expectError(error.Thrown, crypto.privateDecrypt(allocator, privateKey, &([_]u8{0} ** 64)));
    try std.testing.expectEqualStrings("error:03000096:digital envelope routines::operation not supported for this keytype", utils.errors.lastErrorMessage());

    // The same for an Ed25519 key.
    const edPublic = try crypto.createPublicKey(allocator, "-----BEGIN PUBLIC KEY-----\nMCowBQYDK2VwAyEAjS+NunLOstVECDmDQPLqwrZg0dFpzIq47ztCmq9hEMA=\n-----END PUBLIC KEY-----\n");
    defer edPublic.destroy(allocator);
    try std.testing.expectError(error.Thrown, crypto.publicEncrypt(allocator, std.testing.io, edPublic, "x"));
    try std.testing.expectEqualStrings("error:03000096:digital envelope routines::operation not supported for this keytype", utils.errors.lastErrorMessage());
}

test "createPrivateKey fails for an encrypted key instead of asking for a passphrase" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.Thrown, crypto.createPrivateKey(allocator, encrypted_private_key_pem));
    try std.testing.expectEqualStrings("error:1E08010C:DECODER routines::unsupported", utils.errors.lastErrorMessage());
}

test "exportPrivateKey and exportPublicKey give the DER the keys hold" {
    const allocator = std.testing.allocator;
    const privateKeyFixture = try fixtures.readFixture(allocator, "ts-private.pem");
    defer allocator.free(privateKeyFixture);
    const privateKey = try crypto.createPrivateKey(allocator, privateKeyFixture);
    defer privateKey.destroy(allocator);
    const privateDer = try crypto.exportPrivateKey(allocator, privateKey, .der);
    defer allocator.free(privateDer);
    try std.testing.expectEqualSlices(u8, privateKey.pkcs8, privateDer);

    // The DER is the base64 body of the PEM.
    const privatePem = try crypto.exportPrivateKey(allocator, privateKey, .pem);
    defer allocator.free(privatePem);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    var lines = std.mem.tokenizeScalar(u8, privatePem, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "-----")) {
            try body.appendSlice(allocator, line);
        }
    }
    const decoded = try allocator.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(body.items));
    defer allocator.free(decoded);
    try std.base64.standard.Decoder.decode(decoded, body.items);
    try std.testing.expectEqualSlices(u8, privateDer, decoded);
    const publicDer = try crypto.exportPublicKey(allocator, crypto.createPublicKeyFromPrivateKey(privateKey), .der);
    defer allocator.free(publicDer);
    try std.testing.expectEqualSlices(u8, privateKey.public_key.spki, publicDer);
}

test "generateKeyPairSync reports the libcrypto error for a modulus that is too small or too large" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.Thrown, crypto.generateKeyPairSync(allocator, std.testing.io, 1));
    try std.testing.expect(utils.errors.lastErrorMessage().len > 0);
    try std.testing.expectError(error.Thrown, crypto.generateKeyPairSync(allocator, std.testing.io, @as(usize, std.math.maxInt(c_int)) + 1));
    try std.testing.expectEqualStrings("modulusLength 2147483648 is too large", utils.errors.lastErrorMessage());
}

test "createSign supports only SHA256, like the callers" {
    try std.testing.expectError(error.Thrown, crypto.createSign(std.testing.allocator, "SHA1x"));
    try std.testing.expectEqualStrings("Invalid digest: SHA1x", utils.errors.lastErrorMessage());
}

test "sign fails for a key that is not a private key" {
    const allocator = std.testing.allocator;
    var signer = try crypto.createSign(allocator, "SHA256");
    defer signer.deinit();
    try signer.update("photosphere");
    try std.testing.expectError(error.Thrown, signer.sign(allocator, "garbage"));
}

test "Sign.sign refuses keys that cannot sign with SHA-256, with the errors Node gives" {
    const allocator = std.testing.allocator;
    var signer = try crypto.createSign(allocator, "SHA256");
    defer signer.deinit();
    try signer.update("x");

    // An Ed25519 key, which signs in one go without a separate digest.
    try std.testing.expectError(error.Thrown, signer.sign(allocator, "-----BEGIN PRIVATE KEY-----\nMC4CAQAwBQYDK2VwBCIEIPGvf7MAn4THs5ynWMeoXVBmB98AVq7oL2qwp27ss5+V\n-----END PRIVATE KEY-----\n"));
    try std.testing.expectEqualStrings("Unsupported crypto operation", utils.errors.lastErrorMessage());

    // An X25519 key, which is for key agreement and cannot sign.
    try std.testing.expectError(error.Thrown, signer.sign(allocator, "-----BEGIN PRIVATE KEY-----\nMC4CAQAwBQYDK2VuBCIEIFC1BHVUd7wpW+CCfRbnyyOzYTPXFumyuZWh+oIr2P9H\n-----END PRIVATE KEY-----\n"));
    try std.testing.expectEqualStrings("error:03000096:digital envelope routines::operation not supported for this keytype", utils.errors.lastErrorMessage());
}

//
// Signing with an RSA key whose modulus is too short to hold a SHA-256 PKCS#1 v1.5 signature block fails with the
// error Node reports (checked against Node 24 with the same key).
//
test "Sign.sign reports the Node error for an RSA key that is too small to sign with SHA-256" {
    const allocator = std.testing.allocator;
    const keyPair = try crypto.generateKeyPairSync(allocator, std.testing.io, 384);
    defer keyPair.deinit(allocator);
    var signer = try crypto.createSign(allocator, "SHA256");
    defer signer.deinit();
    try signer.update("x");
    try std.testing.expectError(error.Thrown, signer.sign(allocator, keyPair.privateKey));
    try std.testing.expectEqualStrings("error:02000070:rsa routines::digest too big for rsa key", utils.errors.lastErrorMessage());
}

//
// Decodes the base64 body of a PEM text.
//
fn pemBody(allocator: std.mem.Allocator, pem: []const u8) ![]u8 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    var lines = std.mem.splitScalar(u8, pem, '\n');
    while (lines.next()) |line| {
        if (line.len > 0 and !std.mem.startsWith(u8, line, "-----")) {
            try body.appendSlice(allocator, line);
        }
    }
    const decoded = try allocator.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(body.items));
    try std.base64.standard.Decoder.decode(decoded, body.items);
    return decoded;
}

test "publicEncrypt and privateDecrypt report libcrypto's error for keys it cannot use for RSA" {
    const allocator = std.testing.allocator;

    // Keys that say they are RSA and are not (unreadable DER, and an EC key), built by hand because createPublicKey and
    // createPrivateKey never make one: libcrypto refuses them itself.
    const unreadablePublic: crypto.PublicKey = .{
        .spki = "not a key",
        .is_rsa = true,
        .modulus_length = 256,
    };
    try std.testing.expectError(error.Thrown, crypto.publicEncrypt(allocator, std.testing.io, &unreadablePublic, "data"));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "error:") != null);
    const ecPublicSpki = try pemBody(allocator, ec_public_key_pem);
    defer allocator.free(ecPublicSpki);
    const ecPublic: crypto.PublicKey = .{
        .spki = ecPublicSpki,
        .is_rsa = true,
        .modulus_length = 64,
    };
    try std.testing.expectError(error.Thrown, crypto.publicEncrypt(allocator, std.testing.io, &ecPublic, "data"));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "error:") != null);

    const unreadablePrivate: crypto.PrivateKey = .{
        .pkcs8 = "not a key",
        .public_key = unreadablePublic,
    };
    try std.testing.expectError(error.Thrown, crypto.privateDecrypt(allocator, &unreadablePrivate, "data"));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "error:") != null);
    const ecPrivatePkcs8 = try pemBody(allocator, ec_private_key_pem);
    defer allocator.free(ecPrivatePkcs8);
    const ecPrivate: crypto.PrivateKey = .{
        .pkcs8 = ecPrivatePkcs8,
        .public_key = ecPublic,
    };
    try std.testing.expectError(error.Thrown, crypto.privateDecrypt(allocator, &ecPrivate, "data"));
    try std.testing.expect(std.mem.indexOf(u8, utils.errors.lastErrorMessage(), "error:") != null);
}
