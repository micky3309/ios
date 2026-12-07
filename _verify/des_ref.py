"""Reference DES-ECB used to author-verify the Swift port before it is written.

Tests the exact VNC-Auth path: key = password padded/truncated to 8 bytes with
each byte's bits reversed, then DES-ECB over the 16-byte challenge.

Known-good vectors come from qdesk/rfb/rfb_auth.cpp AuthSelfTest(), which were
produced by an independent implementation (Python cryptography TripleDES with
K1=K2=K3) -- so they are an external oracle, not a self-fulfilling check.
"""

IP = [58,50,42,34,26,18,10,2,60,52,44,36,28,20,12,4,
      62,54,46,38,30,22,14,6,64,56,48,40,32,24,16,8,
      57,49,41,33,25,17,9,1,59,51,43,35,27,19,11,3,
      61,53,45,37,29,21,13,5,63,55,47,39,31,23,15,7]

FP = [40,8,48,16,56,24,64,32,39,7,47,15,55,23,63,31,
      38,6,46,14,54,22,62,30,37,5,45,13,53,21,61,29,
      36,4,44,12,52,20,60,28,35,3,43,11,51,19,59,27,
      34,2,42,10,50,18,58,26,33,1,41,9,49,17,57,25]

E = [32,1,2,3,4,5,4,5,6,7,8,9,8,9,10,11,12,13,
     12,13,14,15,16,17,16,17,18,19,20,21,20,21,22,23,24,25,
     24,25,26,27,28,29,28,29,30,31,32,1]

P = [16,7,20,21,29,12,28,17,1,15,23,26,5,18,31,10,
     2,8,24,14,32,27,3,9,19,13,30,6,22,11,4,25]

PC1 = [57,49,41,33,25,17,9,1,58,50,42,34,26,18,
       10,2,59,51,43,35,27,19,11,3,60,52,44,36,
       63,55,47,39,31,23,15,7,62,54,46,38,30,22,
       14,6,61,53,45,37,29,21,13,5,28,20,12,4]

PC2 = [14,17,11,24,1,5,3,28,15,6,21,10,
       23,19,12,4,26,8,16,7,27,20,13,2,
       41,52,31,37,47,55,30,40,51,45,33,48,
       44,49,39,56,34,53,46,42,50,36,29,32]

SHIFTS = [1,1,2,2,2,2,2,2,1,2,2,2,2,2,2,1]

SBOX = [
 [[14,4,13,1,2,15,11,8,3,10,6,12,5,9,0,7],
  [0,15,7,4,14,2,13,1,10,6,12,11,9,5,3,8],
  [4,1,14,8,13,6,2,11,15,12,9,7,3,10,5,0],
  [15,12,8,2,4,9,1,7,5,11,3,14,10,0,6,13]],
 [[15,1,8,14,6,11,3,4,9,7,2,13,12,0,5,10],
  [3,13,4,7,15,2,8,14,12,0,1,10,6,9,11,5],
  [0,14,7,11,10,4,13,1,5,8,12,6,9,3,2,15],
  [13,8,10,1,3,15,4,2,11,6,7,12,0,5,14,9]],
 [[10,0,9,14,6,3,15,5,1,13,12,7,11,4,2,8],
  [13,7,0,9,3,4,6,10,2,8,5,14,12,11,15,1],
  [13,6,4,9,8,15,3,0,11,1,2,12,5,10,14,7],
  [1,10,13,0,6,9,8,7,4,15,14,3,11,5,2,12]],
 [[7,13,14,3,0,6,9,10,1,2,8,5,11,12,4,15],
  [13,8,11,5,6,15,0,3,4,7,2,12,1,10,14,9],
  [10,6,9,0,12,11,7,13,15,1,3,14,5,2,8,4],
  [3,15,0,6,10,1,13,8,9,4,5,11,12,7,2,14]],
 [[2,12,4,1,7,10,11,6,8,5,3,15,13,0,14,9],
  [14,11,2,12,4,7,13,1,5,0,15,10,3,9,8,6],
  [4,2,1,11,10,13,7,8,15,9,12,5,6,3,0,14],
  [11,8,12,7,1,14,2,13,6,15,0,9,10,4,5,3]],
 [[12,1,10,15,9,2,6,8,0,13,3,4,14,7,5,11],
  [10,15,4,2,7,12,9,5,6,1,13,14,0,11,3,8],
  [9,14,15,5,2,8,12,3,7,0,4,10,1,13,11,6],
  [4,3,2,12,9,5,15,10,11,14,1,7,6,0,8,13]],
 [[4,11,2,14,15,0,8,13,3,12,9,7,5,10,6,1],
  [13,0,11,7,4,9,1,10,14,3,5,12,2,15,8,6],
  [1,4,11,13,12,3,7,14,10,15,6,8,0,5,9,2],
  [6,11,13,8,1,4,10,7,9,5,0,15,14,2,3,12]],
 [[13,2,8,4,6,15,11,1,10,9,3,14,5,0,12,7],
  [1,15,13,8,10,3,7,4,12,5,6,11,0,14,9,2],
  [7,11,4,1,9,12,14,2,0,6,10,13,15,3,5,8],
  [2,1,14,7,4,10,8,13,15,12,9,0,3,5,6,11]],
]


def _bits(data: bytes) -> list:
    out = []
    for b in data:
        for i in range(7, -1, -1):
            out.append((b >> i) & 1)
    return out


def _bytes(bits: list) -> bytes:
    out = bytearray()
    for i in range(0, len(bits), 8):
        v = 0
        for b in bits[i:i + 8]:
            v = (v << 1) | b
        out.append(v)
    return bytes(out)


def _permute(bits: list, table: list) -> list:
    return [bits[p - 1] for p in table]


def _subkeys(key: bytes) -> list:
    kb = _permute(_bits(key), PC1)          # 56
    c, d = kb[:28], kb[28:]
    keys = []
    for shift in SHIFTS:
        c = c[shift:] + c[:shift]
        d = d[shift:] + d[:shift]
        keys.append(_permute(c + d, PC2))    # 48
    return keys


def des_encrypt_block(key: bytes, block: bytes) -> bytes:
    assert len(key) == 8 and len(block) == 8
    subkeys = _subkeys(key)
    b = _permute(_bits(block), IP)
    l, r = b[:32], b[32:]
    for k in subkeys:
        er = _permute(r, E)                  # 48
        x = [er[i] ^ k[i] for i in range(48)]
        out = []
        for s in range(8):
            six = x[s * 6:(s + 1) * 6]
            row = (six[0] << 1) | six[5]
            col = (six[1] << 3) | (six[2] << 2) | (six[3] << 1) | six[4]
            v = SBOX[s][row][col]
            out.extend([(v >> 3) & 1, (v >> 2) & 1, (v >> 1) & 1, v & 1])
        f = _permute(out, P)
        l, r = r, [l[i] ^ f[i] for i in range(32)]
    return _bytes(_permute(r + l, FP))


def rfb_key(password: str) -> bytes:
    raw = password.encode('latin-1', 'replace')[:8].ljust(8, b'\x00')
    out = bytearray()
    for b in raw:
        r = 0
        for bit in range(8):
            r = ((r << 1) | ((b >> bit) & 1)) & 0xFF
        out.append(r)
    return bytes(out)


def vnc_response(password: str, challenge: bytes) -> bytes:
    k = rfb_key(password)
    return des_encrypt_block(k, challenge[:8]) + des_encrypt_block(k, challenge[8:16])


def hx(b: bytes) -> str:
    return b.hex()


fail = 0
key = rfb_key("password")
print("key(password)      =", hx(key), "expected 0e86ceceeef64e26",
      "OK" if hx(key) == "0e86ceceeef64e26" else "**FAIL**")
fail += hx(key) != "0e86ceceeef64e26"
print("key(password123)   =", hx(rfb_key("password123")),
      "OK" if rfb_key("password123") == key else "**FAIL**")

vectors = [
    ("zero-challenge", b"\x00" * 16, "ff97502e9422f089ff97502e9422f089"),
    ("ff-challenge", b"\xff" * 16, "304754b2dbcfd942304754b2dbcfd942"),
    ("seq-challenge", bytes(range(1, 17)), "abd26395c6fb36af4213133396e381c4"),
]
for name, chal, expect in vectors:
    got = hx(vnc_response("password", chal))
    ok = got == expect
    fail += not ok
    print(f"{name:16s} = {got} expected {expect} {'OK' if ok else '**FAIL**'}")

# Extra independent cross-check: the classic NIST-ish DES test vector
# key=133457799BBCDFF1 plaintext=0123456789ABCDEF -> 85E813540F0AB405
nist = des_encrypt_block(bytes.fromhex("133457799BBCDFF1"),
                         bytes.fromhex("0123456789ABCDEF"))
ok = nist.hex() == "85e813540f0ab405"
fail += not ok
print("NIST DES vector    =", nist.hex(), "expected 85e813540f0ab405",
      "OK" if ok else "**FAIL**")

print("\nRESULT:", "ALL PASS" if fail == 0 else f"{fail} FAILURES")
