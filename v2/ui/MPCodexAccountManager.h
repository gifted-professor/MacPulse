/*
 * MacPulse — GPT / Codex OAuth account switcher (zero reverse proxy).
 *
 *  - Switches Codex's own OAuth sign-in (~/.codex/auth.json) directly without
 *    modifying ~/.codex/config.toml or routing requests through any proxy.
 *  - Dual backend:
 *      1) Magpie bridge (preferred when `magpie` CLI is installed): shares
 *         ~/.config/magpie/logins.json and its file locks via
 *         `MAGPIE_NO_KEYCHAIN=1 magpie accounts ...`, preventing OpenAI
 *         rotating refresh_token conflicts with Magpie / carpool-guard.
 *      2) Native fallback (when `magpie` is absent): private 0600 vault in
 *         ~/.config/macpulse/codex_accounts.json, official `codex login` in
 *         an isolated temporary CODEX_HOME for adding accounts, flock-guarded
 *         save-back of rotated refresh_tokens on explicit switches, atomic 0600 swap of
 *         ~/.codex/auth.json, and direct wham/usage quota queries.
 *
 * SECURITY: OAuth tokens never enter mp_codex_accounts_t, logs, SHM, HTTP
 * telemetry, or UserDefaults. Temporary credential buffers are wiped with
 * memset_s immediately after extracting non-secret display metadata.
 */
#import <Foundation/Foundation.h>
#include <stdbool.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

#define MP_CODEX_MAX_ACCOUNTS 16

typedef enum {
    MPCodexBackendNone   = 0,
    MPCodexBackendMagpie = 1,
    MPCodexBackendNative = 2,
} mp_codex_backend_t;

typedef struct {
    char    email[96];
    char    account_id[64];
    char    plan_label[32];
    bool    active;
    bool    has_quota;
    float   used_pct;             /* primary window (7d preferred), 0..100 */
    int32_t window_mins;          /* 10080 = 7d, 300 = 5h */
    int64_t resets_at;            /* epoch seconds, 0 = unknown */
    bool    has_secondary;
    float   secondary_used_pct;
    int32_t secondary_window_mins;
    int64_t secondary_resets_at;
    char    error_msg[64];
} mp_codex_account_t;

typedef struct {
    mp_codex_backend_t backend;
    bool               has_cli;            /* magpie or codex CLI detected on this Mac */
    uint32_t           count;
    mp_codex_account_t accounts[MP_CODEX_MAX_ACCOUNTS];
    bool               loading;
    bool               switching;
    bool               adding;
    int64_t            updated_at;
    char               active_email[96];
    char               switching_email[96];
    char               status_msg[96];
    bool               status_is_error;
} mp_codex_accounts_t;

/* Main-thread coordinator interface. All callbacks fire on the main thread. */
@interface MPCodexAccountManager : NSObject

@property (nonatomic, readonly) const mp_codex_accounts_t *state;
@property (nonatomic, copy, nullable) void (^onUpdate)(const mp_codex_accounts_t *state);
/* Fired after an account switch or new OAuth login succeeds so MPQuotaMonitor
 * can immediately refresh the live Codex quota bar. */
@property (nonatomic, copy, nullable) void (^onDidSwitchAccount)(void);

/* Test / fixture overrides (set before calling any async methods). */
@property (atomic, copy, nullable) NSString *overrideHome;
@property (atomic, copy, nullable) NSString *overrideMagpieBinary;
@property (atomic, copy, nullable) NSString *overrideCodexBinary;
@property (atomic, assign) BOOL forceNativeBackend;

/* Read-only local load (zero subprocess). The active Codex identity is visible
 * even if the user has never saved it in the native vault. */
- (void)loadCachedAsync;

/* Refreshes account list and live per-account quotas off the main thread.
 * Native refresh caches quota metadata only for accounts already in the vault.
 * force=NO throttles to >= 60 s; force=YES throttles to >= 3 s. */
- (void)refreshAccounts:(BOOL)force;

/* Switches ~/.codex/auth.json to the given email (zero reverse proxy). */
- (void)switchToEmail:(NSString *)email;

/* Switches ~/.codex/auth.json to the next available account with remaining room. */
- (void)switchToNextAccount;

/* Starts an official ChatGPT OAuth browser login flow to add a new account.
 * Calling while already adding is a no-op; use cancelAddAccount to abort. */
- (void)startAddAccount;
- (void)cancelAddAccount;

/* Cancels any in-flight interactive OAuth login child (call on app quit). */
- (void)cancelActiveOperations;

@end

NS_ASSUME_NONNULL_END
