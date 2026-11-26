/**
 * Browser WebAuthn / Passkey helpers (FIDO2 Level 2/3, Apple Passwords / iCloud Keychain,
 * Chrome/Android, Windows Hello, 1Password, and cross-device hybrid QR transport).
 */

export interface SerializedAttestationCredential {
  id: string
  rawId: string
  type: string
  authenticatorAttachment?: string
  response: {
    clientDataJSON: string
    attestationObject: string
    transports: string[]
  }
}

export interface SerializedAssertionCredential {
  id: string
  rawId: string
  type: string
  authenticatorAttachment?: string
  response: {
    clientDataJSON: string
    authenticatorData: string
    signature: string
    userHandle: string
  }
}

export function isSecureWebAuthnContext(): boolean {
  if (typeof window === 'undefined') return false
  if (window.isSecureContext) return true
  const host = window.location?.hostname ?? ''
  return (
    window.location?.protocol === 'https:' ||
    host === 'localhost' ||
    host === '127.0.0.1' ||
    host === '::1' ||
    host === '[::1]'
  )
}

export function isPasskeySupported(): boolean {
  return (
    typeof window !== 'undefined' &&
    isSecureWebAuthnContext() &&
    typeof window.PublicKeyCredential !== 'undefined' &&
    typeof navigator !== 'undefined' &&
    typeof navigator.credentials?.create === 'function' &&
    typeof navigator.credentials?.get === 'function'
  )
}

export async function isConditionalMediationAvailable(): Promise<boolean> {
  if (!isPasskeySupported()) return false
  try {
    if (typeof PublicKeyCredential.isConditionalMediationAvailable === 'function') {
      return await PublicKeyCredential.isConditionalMediationAvailable()
    }
    return false
  } catch {
    return false
  }
}

export function base64UrlToUint8Array(base64Url: string): Uint8Array<ArrayBuffer> {
  const normalized = base64Url.trim().replace(/-/g, '+').replace(/_/g, '/')
  const padLen = (4 - (normalized.length % 4)) % 4
  const padded = normalized + '='.repeat(padLen)
  const binary = atob(padded)
  const buffer = new ArrayBuffer(binary.length)
  const bytes = new Uint8Array(buffer)
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i)
  }
  return bytes
}

export function uint8ArrayToBase64Url(input: ArrayBuffer | Uint8Array): string {
  const bytes = input instanceof Uint8Array ? input : new Uint8Array(input)
  let binary = ''
  for (let i = 0; i < bytes.length; i++) {
    binary += String.fromCharCode(bytes[i])
  }
  return btoa(binary).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')
}

function normalizeTransports(raw: unknown): AuthenticatorTransport[] | undefined {
  if (!Array.isArray(raw)) return undefined
  const allowed = new Set<string>([
    'ble',
    'cable',
    'hybrid',
    'internal',
    'nfc',
    'smart-card',
    'usb',
  ])
  const filtered = raw.filter(
    (item): item is AuthenticatorTransport => typeof item === 'string' && allowed.has(item),
  )
  return filtered.length > 0 ? filtered : undefined
}

function parseCredentialDescriptors(raw: unknown): PublicKeyCredentialDescriptor[] | undefined {
  if (!Array.isArray(raw) || raw.length === 0) return undefined
  const descriptors: PublicKeyCredentialDescriptor[] = []
  for (const item of raw) {
    if (!item || typeof item !== 'object') continue
    const rec = item as Record<string, unknown>
    if (typeof rec.id !== 'string' || !rec.id) continue
    const transports = normalizeTransports(rec.transports)
    descriptors.push({
      type: 'public-key',
      id: base64UrlToUint8Array(rec.id),
      ...(transports ? { transports } : {}),
    })
  }
  return descriptors.length > 0 ? descriptors : undefined
}

export async function createPasskeyCredential(
  serverPublicKey: Record<string, unknown>,
  signal?: AbortSignal,
): Promise<SerializedAttestationCredential> {
  if (!isSecureWebAuthnContext()) {
    throw new Error(
      '通行密钥仅支持在 HTTPS 安全域名或 http://localhost 下使用，请通过加密域名访问控制台',
    )
  }
  if (!isPasskeySupported()) {
    throw new Error('当前浏览器或系统版本不支持 WebAuthn 通行密钥')
  }

  // Handle optional nested { publicKey: ... } or direct publicKey options object
  const rawOpts =
    serverPublicKey.publicKey && typeof serverPublicKey.publicKey === 'object'
      ? (serverPublicKey.publicKey as Record<string, unknown>)
      : serverPublicKey

  const rp = (rawOpts.rp ?? { name: 'SSH Mon' }) as PublicKeyCredentialRpEntity
  const rawUser = (rawOpts.user ?? {}) as Record<string, unknown>
  const challengeStr = typeof rawOpts.challenge === 'string' ? rawOpts.challenge : ''
  const userIdStr = typeof rawUser.id === 'string' ? rawUser.id : ''

  if (!challengeStr || !userIdStr) {
    throw new Error('服务端返回的通行密钥注册挑战参数不完整')
  }

  const pubKeyCredParams: PublicKeyCredentialParameters[] = Array.isArray(
    rawOpts.pubKeyCredParams,
  )
    ? (rawOpts.pubKeyCredParams as PublicKeyCredentialParameters[])
    : [
        { type: 'public-key', alg: -7 },
        { type: 'public-key', alg: -8 },
        { type: 'public-key', alg: -257 },
      ]

  const excludeCredentials = parseCredentialDescriptors(rawOpts.excludeCredentials)

  const creationOptions: PublicKeyCredentialCreationOptions = {
    rp,
    user: {
      id: base64UrlToUint8Array(userIdStr),
      name: typeof rawUser.name === 'string' ? rawUser.name : 'user',
      displayName:
        typeof rawUser.displayName === 'string'
          ? rawUser.displayName
          : typeof rawUser.name === 'string'
            ? rawUser.name
            : 'user',
    },
    challenge: base64UrlToUint8Array(challengeStr),
    pubKeyCredParams,
    timeout: typeof rawOpts.timeout === 'number' ? rawOpts.timeout : 60000,
    attestation:
      (rawOpts.attestation as AttestationConveyancePreference | undefined) ?? 'none',
    authenticatorSelection:
      (rawOpts.authenticatorSelection as AuthenticatorSelectionCriteria | undefined) ?? {
        residentKey: 'required',
        requireResidentKey: true,
        userVerification: 'preferred',
      },
    ...(excludeCredentials ? { excludeCredentials } : {}),
  }

  const cred = (await navigator.credentials.create({
    publicKey: creationOptions,
    ...(signal ? { signal } : {}),
  })) as PublicKeyCredential | null

  if (!cred) {
    throw new Error('未能创建通行密钥凭证，请重试')
  }

  const response = cred.response as AuthenticatorAttestationResponse
  const transports =
    typeof response.getTransports === 'function' ? response.getTransports() : []

  return {
    id: cred.id,
    rawId: uint8ArrayToBase64Url(cred.rawId),
    type: cred.type,
    ...(cred.authenticatorAttachment
      ? { authenticatorAttachment: cred.authenticatorAttachment }
      : {}),
    response: {
      clientDataJSON: uint8ArrayToBase64Url(response.clientDataJSON),
      attestationObject: uint8ArrayToBase64Url(response.attestationObject),
      transports,
    },
  }
}

export async function getPasskeyAssertion(
  serverPublicKey: Record<string, unknown>,
  options: {
    mediation?: 'optional' | 'conditional'
    signal?: AbortSignal
  } = {},
): Promise<SerializedAssertionCredential> {
  if (!isSecureWebAuthnContext()) {
    throw new Error(
      '通行密钥仅支持在 HTTPS 安全域名或 http://localhost 下使用，请通过加密域名访问控制台',
    )
  }
  if (!isPasskeySupported()) {
    throw new Error('当前浏览器或系统版本不支持 WebAuthn 通行密钥')
  }

  const rawOpts =
    serverPublicKey.publicKey && typeof serverPublicKey.publicKey === 'object'
      ? (serverPublicKey.publicKey as Record<string, unknown>)
      : serverPublicKey

  const challengeStr = typeof rawOpts.challenge === 'string' ? rawOpts.challenge : ''
  if (!challengeStr) {
    throw new Error('服务端返回的通行密钥登录挑战参数不完整')
  }

  const allowCredentials = parseCredentialDescriptors(rawOpts.allowCredentials)

  const requestOptions: PublicKeyCredentialRequestOptions = {
    challenge: base64UrlToUint8Array(challengeStr),
    ...(typeof rawOpts.rpId === 'string' && rawOpts.rpId ? { rpId: rawOpts.rpId } : {}),
    timeout: typeof rawOpts.timeout === 'number' ? rawOpts.timeout : 60000,
    userVerification:
      (rawOpts.userVerification as UserVerificationRequirement | undefined) ?? 'preferred',
    ...(allowCredentials ? { allowCredentials } : {}),
  }

  const credentialRequestInit: CredentialRequestOptions = {
    publicKey: requestOptions,
    ...(options.mediation
      ? { mediation: options.mediation as CredentialMediationRequirement }
      : {}),
    ...(options.signal ? { signal: options.signal } : {}),
  }

  const cred = (await navigator.credentials.get(
    credentialRequestInit,
  )) as PublicKeyCredential | null

  if (!cred) {
    throw new Error('未获取到通行密钥签名断言，请重试')
  }

  const response = cred.response as AuthenticatorAssertionResponse

  return {
    id: cred.id,
    rawId: uint8ArrayToBase64Url(cred.rawId),
    type: cred.type,
    ...(cred.authenticatorAttachment
      ? { authenticatorAttachment: cred.authenticatorAttachment }
      : {}),
    response: {
      clientDataJSON: uint8ArrayToBase64Url(response.clientDataJSON),
      authenticatorData: uint8ArrayToBase64Url(response.authenticatorData),
      signature: uint8ArrayToBase64Url(response.signature),
      userHandle: response.userHandle ? uint8ArrayToBase64Url(response.userHandle) : '',
    },
  }
}

export function isPasskeyAbortError(err: unknown): boolean {
  if (!err || typeof err !== 'object') return false
  const name = 'name' in err && typeof err.name === 'string' ? err.name : ''
  return name === 'AbortError'
}

export function formatWebAuthnError(err: unknown): string {
  if (!isSecureWebAuthnContext()) {
    return '通行密钥要求运行在 HTTPS 安全上下文或 http://localhost 本地环境，请使用 HTTPS 访问后再试'
  }
  if (err && typeof err === 'object') {
    const name = 'name' in err && typeof err.name === 'string' ? err.name : ''
    const message = 'message' in err && typeof err.message === 'string' ? err.message : ''

    if (name === 'AbortError') {
      return '通行密钥请求已中断'
    }
    if (name === 'InvalidStateError') {
      return '当前设备或 iCloud 密码钥匙串中已存在该通行密钥，无需重复添加'
    }
    if (name === 'SecurityError') {
      return '安全域校验未通过：请确认通过 HTTPS（或 localhost）且与配置的站点域名一致访问'
    }
    if (name === 'NotSupportedError') {
      return '当前浏览器或验证器不支持所需的 FIDO2 公钥算法（ES256 / Ed25519 / RS256）'
    }
    if (name === 'NotAllowedError') {
      return '通行密钥验证已取消或超时（若本机未存密钥，可在弹窗中选择「使用手机或平板扫码」调用 iOS 密码验证）'
    }
    if (message) {
      return message
    }
  }
  return '通行密钥验证失败，请稍后重试或改用账号密码登录'
}
