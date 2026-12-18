import Foundation

/// Real, synthetic test-only key material generated for P2-09 R2 on 2026-12-14 (never used anywhere else):
/// `openssl genrsa -aes128|-des3 -passout pass:<passphrase>` (traditional `Proc-Type: 4,ENCRYPTED` PEM, OpenSSL 1.1.1q),
/// public lines from `ssh-keygen -y -P <passphrase>`; the certificate from `ssh-keygen -s ca -I r2-user -n example`.
/// Shared verbatim by the SPM tests and the iOS simulator runner (`App/Tests/Prototypes/run-ios-p209-r2.sh`).
enum P209R2KeyFixtures {
    static let passphrase = "r2-fixture-passphrase"

    static let rsaAES128PEM = """
    -----BEGIN RSA PRIVATE KEY-----
    Proc-Type: 4,ENCRYPTED
    DEK-Info: AES-128-CBC,F754333BD4E6AAC89944D78C3B01F71C

    +4Ywrxj+f3OY+S6sPwpw4pDufaN/l847MGRHqH+pUPF16+Rm/BAlUDYIx0rRuCPm
    gTcUBza5kM8rtR9eIB8sDLaX5zPZ/aZLbtkq80B9EIBh+aN3UhZIRvvLV3cGLdqq
    1fmr+dVGSTwBEz4ElMS7IdmP1H3md4yn2OR2dt9ltb1oK+bm/0YgQXYFXK6VCUBF
    v+3BY7cz7A0AG+K2jwQ+7sSpUhwxBNmaOes8Sthf2YzR8nJ57W6MKasfPR4uHReP
    TYIie/Lw+e/eeUerbJhNETVWV38I7oI/fq+ysVkSi/ZN+oDviNTx8AhPU3xSHeOG
    ltVbmVsv9CKqHSpiG79A/AMEOG0/qr3XdvvuF9Gxwt+nkTrQ+M5yjKER9lmBB/yl
    bWGV/E4MSh/5C9wZh9PyCnvPnKkW1oZZ4RAiw07jdhaph13E73ej7SIDbZCsakzW
    BLuXmjdaoPvDNli8kyEzDK+5Vnr86ofLjbFxEm/8JC3vWE91GR5YFX1FU5dwzRQo
    Q51f+YlNm9+2Yj3JmgzqOYif7FDxtsSOAWHZXK5MZcT7ZzKtO9Be0V7ei/zACPd4
    nbS8ag+iSEMOV9GaA52VRIPajROsz4ZgdE/suVDpbJg0aqLUNPkO6HgLdvkgzTQI
    9rAE+MlNHLQwpqdBUig7VX5P0xROHNo6CjOLg0earq+7Rb68mvAv9tJH3SNgG/7H
    yyVP1/STBA/+LXW/MY62wR80zSbfVk/HmXJH953lgceulgofnxsxkrVLCwPMKToU
    Eyu67cZX6sEbKmvZC9zPeHXndL+6vS9mvMlzQHNGhKJSf2AXvmVjFI0eO6RpAj2H
    ZsweU+reVHngw4u4pViMYt95JjgtRB4R+O8mTf+d8bitbvjfkJfx68uQkyierm3X
    nesNEyhs//lJ6OOupguRnbptsQb374Vz0Hi06XvsWj6+dlPQmucXmXghjHGsgG6x
    bXsw6Q5OqE6kX4uS87VVprRcN+A4BNxkhTvrnSmyso9XWaGCro2+zXQf9+OsNLb1
    irqxVfVPRO400UVoTz7VYoubbkqXvjedKRNLhvXh9RuGxXBrrIEwbMfdxLrHnv1b
    wP1k/eziPCx6jM08Wz0C7SBL7/x7EXecXhHglXEmQu+JDYIb89R5o9DMELOfBiQ3
    fda6emcQC5JW1/wKwT4K9J6C0yBlqV+KnRv33X8l9VtuGraFdQc+BsNeqrv4VpZf
    s1ZL4HCX33xkCx8VsspiwyVGSf0m471oWZCFXqA/tkbAtSi1lSiirEBwQsFIJ82E
    whlb6T5ALiCbuBnHrbJaXj5c8c8GfZNxoqGX2fAVMb/bTVr1ObyVeZYpa/3lNKN4
    knprCvoabvvpCJK+u08LYmWKfODp7pAC5JB+Sci8VCQjLp/eGFb1VPe2L0HivlCO
    UX50WWXZgv3itKSv1xZIjJGvD2149LUNexDvaQSQ7gxDnYeVBKyPU/mNvr/AYnwU
    xYVdNKW1d3Hzlas8L9k4a3iEAC9SCXEKPViA+Lmklhqnn1iDHyLw5jtg97scVfT0
    rpnMhkWqu/XIi+7KdxbdaV7f3phIEU8WR0O3T4sbgYF4fcxfz9RpT7aJPV7eaHR9
    -----END RSA PRIVATE KEY-----
    """

    static let rsaAES128PublicKey = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQC2QKpfKiSPlnS9C6ikNjst3UBOWenizbqdufNAJikZSKLb5mGczwIS12ZUpjPXjJBtIYkHGPgmErVnpK7HKkijUGJaUxBwp5MZPi1bbS9KobCV3KX7aahO61lo+6kB7tS5aQxExOmqadODimGP48pzVb2mt8vScvVXVIdURZnVuANVpdrVrk+ABjtrslZOUSKwo99sKviicRcAxACS8DvPowa06aepOYtqChanEmjFrd2p+9UQuyMhex4ObDfnoeNMebqUXYrj4FSMbS4BeoPD7i6NK0bsVfWNWRAB1BAYMjmEWYZL6V3fH/9FdWB7Q9+SerL2DVNcOFFS41E0rB4d"

    static let rsaDES3PEM = """
    -----BEGIN RSA PRIVATE KEY-----
    Proc-Type: 4,ENCRYPTED
    DEK-Info: DES-EDE3-CBC,4598E91CE13FC2AB

    KPPd/PkWiIBZC10K2zexuMZtBBvvV4C6PNNaue7Rn6C7Gi5k/DPk5pXq0m61bslr
    8jGvCceP2Aw3n7t05diwtzzRiCOxIBFQ/ccErSl9wkow7oHU4k8JlYQn7g69i+aZ
    cb5Up2UwQdVXgpKYzSG/j3yVqduJ7HBjwiLmBn6UzLz+xnOBpNm2A2k+ZMAj1eAo
    e0490YQgGFNePEGEEdENYjh/xs/HptE3yB3QM186isUJNmIgNMAu699z6aYTkegz
    aAwQErG5pGJEzqrRxTz80N1yZKCAbLG34s7PoeP4OA7Y4qpo8V3n58FMXTUpF1+A
    57YnU91kz+1IAJEq5StRWJEy8dc1qF+RszEyGFZ0u+XdODb0+QA8WG6xYu44pTsA
    EFg7gkfC3jHSUFz2ZsMBTmZg0e3T2MfhvjKNPwgkQhvASuKvH7SllZYPGaw/nHqO
    6TDJ4x8SPK8r4Gkwckd5yhG5V6HbjSs8QyYCizci7dd7GNsplaroLgI1QwrW1Zho
    cIq4gxZoqYWpkSqsd3CWHTu89621fgEpFXshRK8IkP9FcyeRgqQPP3iWbwInTnhu
    to7bBi3DDmCPRy3uLh5EqaN9DCVN3eRiYMJUbOdtJPCkd4EWSYZrE5VXfaSpE0qU
    dZ8tk9hngUWt9BXojUaM7+6WvjEOltI8GPMxUwtoBpqBGopWD+qpnQw3A40mse5H
    rKGWUppEeSjl7r+KTcsOtlqyvp+R4BFTXIo9hobvYORP7fFtRgfZ+f3n7WT1K5gY
    UaTb/pnXUsYhKVmHn4w6Jx3+NVhkAig9A4+ruSAxBNJ2HQ1BOxPlpg==
    -----END RSA PRIVATE KEY-----
    """

    static let rsaDES3PublicKey = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAAAgQCiBLUJ9CXBhTc4TNzCzTZa0LjXnejyUJcBy4eExASn8GfXmWNuG7QEPm504r0UXQ1w1Jp6K20G+fW+9gkn0rr5LmFo8Zm905pjArw06Ful0wUaBKmSKT9cXbNFcZ/6i/b2YGbKxZPfvWDxIyf6nOPiCCMyqAity1ZVdKtTExdkvw=="

    static let ed25519CertificateLine = "ssh-ed25519-cert-v01@openssh.com AAAAIHNzaC1lZDI1NTE5LWNlcnQtdjAxQG9wZW5zc2guY29tAAAAIPwmnbM25wFK72lWomFLc8KMP8Dh3Yj5qgInC6kN/FTfAAAAIK0tUjKx44O2Fh4IrC0dzjx2tR2ofQBw7vJJe5sarHPlAAAAAAAAAAAAAAABAAAAB3IyLXVzZXIAAAALAAAAB2V4YW1wbGUAAAAAayALAAAAAAB97A4+AAAAAAAAAIIAAAAVcGVybWl0LVgxMS1mb3J3YXJkaW5nAAAAAAAAABdwZXJtaXQtYWdlbnQtZm9yd2FyZGluZwAAAAAAAAAWcGVybWl0LXBvcnQtZm9yd2FyZGluZwAAAAAAAAAKcGVybWl0LXB0eQAAAAAAAAAOcGVybWl0LXVzZXItcmMAAAAAAAAAAAAAADMAAAALc3NoLWVkMjU1MTkAAAAg49ipjn38yU6JU3Io1riWNscSanP5zgamDQ1RtF8SEOoAAABTAAAAC3NzaC1lZDI1NTE5AAAAQHqSH94dDHZ5OeO8SSx0NNyKj1uMh5lTc7ECogo/Vh52n5Ekem54Q90Q994F3/iJOgTN5ydqI9c6zQSsxoyW9gE="
    /// SHA256 of the complete certificate blob (B.11 certificateFingerprint).
    static let ed25519CertificateFingerprint = "SHA256:z0BShmLdKk+sfkG7V30zU/t/rvudqeFTq3C9ovzi37Y"
    /// SHA256 of the underlying public-key blob (`ssh-keygen -l`); must never substitute for the certificate one.
    static let ed25519KeyFingerprint = "SHA256:6RTEcAL1fiJXsJRKQ7Y+haXzgyK75Lw8Gj6H1mfnaoo"
    static let ed25519PublicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK0tUjKx44O2Fh4IrC0dzjx2tR2ofQBw7vJJe5sarHPl"
}
