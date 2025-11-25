;; DeFi Vault - Advanced Yield Optimization Contract
;; A sophisticated yield vault with time-weighted rewards and auto-compounding

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-insufficient-balance (err u101))
(define-constant err-zero-amount (err u102))
(define-constant err-contract-paused (err u103))
(define-constant err-withdrawal-limit-exceeded (err u104))
(define-constant err-no-shares (err u105))
(define-constant err-calculation-error (err u106))
(define-constant err-reentrancy (err u107))

;; Precision constant for decimal calculations (1,000,000 = 6 decimal places)
(define-constant precision u1000000)

;; Reward rate: 5% annual (500 basis points)
(define-constant base-reward-rate u500)

;; Time multipliers (in precision units)
;; 1 month = ~4,380 blocks (assuming 10 min blocks)
;; 3 months = ~13,140 blocks
;; 6 months = ~26,280 blocks
(define-constant tier-1-blocks u4380)
(define-constant tier-2-blocks u13140)
(define-constant tier-3-blocks u26280)

(define-constant multiplier-base u1000000)   ;; 1.0x
(define-constant multiplier-tier-1 u1200000) ;; 1.2x
(define-constant multiplier-tier-2 u1500000) ;; 1.5x
(define-constant multiplier-tier-3 u2000000) ;; 2.0x

;; Blocks per year (365.25 days * 144 blocks/day)
(define-constant blocks-per-year u52560)

;; Data Variables
(define-data-var total-stx-locked uint u0)
(define-data-var total-shares uint u0)
(define-data-var total-rewards-distributed uint u0)
(define-data-var reward-rate uint base-reward-rate)
(define-data-var contract-paused bool false)
(define-data-var daily-withdrawal-limit uint u0)
(define-data-var reentrancy-guard bool false)

;; Data Maps
(define-map user-shares principal uint)
(define-map user-deposits principal uint)
(define-map user-entry-block principal uint)
(define-map user-last-compound principal uint)
(define-map user-total-rewards principal uint)

;; Read-only functions

(define-read-only (get-total-stx-locked)
    (var-get total-stx-locked)
)

(define-read-only (get-total-shares)
    (var-get total-shares)
)

(define-read-only (get-user-shares (user principal))
    (default-to u0 (map-get? user-shares user))
)

(define-read-only (get-user-deposits (user principal))
    (default-to u0 (map-get? user-deposits user))
)

(define-read-only (get-reward-rate)
    (var-get reward-rate)
)

(define-read-only (is-paused)
    (var-get contract-paused)
)

(define-read-only (get-time-multiplier (user principal))
    (let
        (
            (entry-block (default-to stacks-block-height (map-get? user-entry-block user)))
            (blocks-held (- stacks-block-height entry-block))
        )
        (if (>= blocks-held tier-3-blocks)
            multiplier-tier-3
            (if (>= blocks-held tier-2-blocks)
                multiplier-tier-2
                (if (>= blocks-held tier-1-blocks)
                    multiplier-tier-1
                    multiplier-base
                )
            )
        )
    )
)

(define-read-only (calculate-pending-rewards (user principal))
    (let
        (
            (user-deposit (get-user-deposits user))
            (last-compound-block (default-to (default-to stacks-block-height (map-get? user-entry-block user)) (map-get? user-last-compound user)))
            (blocks-elapsed (- stacks-block-height last-compound-block))
            (multiplier (get-time-multiplier user))
            (rate (var-get reward-rate))
        )
        (if (is-eq user-deposit u0)
            u0
            ;; rewards = (deposit * blocks * rate * multiplier) / (blocks_per_year * precision * precision)
            (/ (* (* (* user-deposit blocks-elapsed) rate) multiplier) (* (* blocks-per-year precision) precision))
        )
    )
)

(define-read-only (get-user-balance (user principal))
    (let
        (
            (user-deposit (get-user-deposits user))
            (pending-rewards (calculate-pending-rewards user))
            (accumulated-rewards (default-to u0 (map-get? user-total-rewards user)))
        )
        (+ user-deposit (+ pending-rewards accumulated-rewards))
    )
)

(define-read-only (get-share-price)
    (let
        (
            (total-stx (var-get total-stx-locked))
            (total-shrs (var-get total-shares))
        )
        (if (is-eq total-shrs u0)
            precision
            (/ (* total-stx precision) total-shrs)
        )
    )
)

;; Private functions

(define-private (set-reentrancy-guard (value bool))
    (var-set reentrancy-guard value)
)

(define-private (check-reentrancy)
    (if (var-get reentrancy-guard)
        err-reentrancy
        (ok true)
    )
)

;; Public functions

(define-public (deposit (amount uint))
    (let
        (
            (sender tx-sender)
            (current-shares (get-user-shares sender))
            (current-deposit (get-user-deposits sender))
            (share-price (get-share-price))
            (shares-to-mint (/ (* amount precision) share-price))
        )
        ;; Guards
        (try! (check-reentrancy))
        (asserts! (not (var-get contract-paused)) err-contract-paused)
        (asserts! (> amount u0) err-zero-amount)
        
        (set-reentrancy-guard true)
        
        ;; Transfer STX from user to contract
        (try! (stx-transfer? amount sender (as-contract tx-sender)))
        
        ;; Update state
        (var-set total-stx-locked (+ (var-get total-stx-locked) amount))
        (var-set total-shares (+ (var-get total-shares) shares-to-mint))
        
        (map-set user-shares sender (+ current-shares shares-to-mint))
        (map-set user-deposits sender (+ current-deposit amount))
        
        ;; Set entry block if first deposit
        (if (is-eq current-deposit u0)
            (map-set user-entry-block sender stacks-block-height)
            true
        )
        
        ;; Set last compound block
        (map-set user-last-compound sender stacks-block-height)
        
        (set-reentrancy-guard false)
        (ok shares-to-mint)
    )
)

(define-public (withdraw (amount uint))
    (let
        (
            (sender tx-sender)
            (user-deposit (get-user-deposits sender))
            (user-shrs (get-user-shares sender))
            (pending-rewards (calculate-pending-rewards sender))
            (accumulated-rewards (default-to u0 (map-get? user-total-rewards sender)))
            (total-balance (+ user-deposit (+ pending-rewards accumulated-rewards)))
            (share-price (get-share-price))
            (shares-to-burn (/ (* amount precision) share-price))
            (daily-limit (var-get daily-withdrawal-limit))
        )
        ;; Guards
        (try! (check-reentrancy))
        (asserts! (not (var-get contract-paused)) err-contract-paused)
        (asserts! (> amount u0) err-zero-amount)
        (asserts! (<= amount total-balance) err-insufficient-balance)
        (asserts! (> user-shrs u0) err-no-shares)
        (asserts! (or (is-eq daily-limit u0) (<= amount daily-limit)) err-withdrawal-limit-exceeded)
        
        (set-reentrancy-guard true)
        
        ;; Update accumulated rewards before withdrawal
        (map-set user-total-rewards sender (+ accumulated-rewards pending-rewards))
        (map-set user-last-compound sender stacks-block-height)
        
        ;; Calculate new values
        (let
            (
                (new-deposit (if (> total-balance amount) (- total-balance amount) u0))
                (new-shares (if (> user-shrs shares-to-burn) (- user-shrs shares-to-burn) u0))
            )
            ;; Update state
            (var-set total-stx-locked (if (> (var-get total-stx-locked) amount) (- (var-get total-stx-locked) amount) u0))
            (var-set total-shares (if (> (var-get total-shares) shares-to-burn) (- (var-get total-shares) shares-to-burn) u0))
            
            (map-set user-shares sender new-shares)
            (map-set user-deposits sender new-deposit)
            
            ;; Reset rewards if full withdrawal
            (if (is-eq new-deposit u0)
                (begin
                    (map-delete user-total-rewards sender)
                    (map-delete user-entry-block sender)
                    (map-delete user-last-compound sender)
                )
                true
            )
            
            ;; Transfer STX to user
            (try! (as-contract (stx-transfer? amount tx-sender sender)))
            
            (set-reentrancy-guard false)
            (ok amount)
        )
    )
)

(define-public (compound-rewards)
    (let
        (
            (sender tx-sender)
            (pending-rewards (calculate-pending-rewards sender))
            (accumulated-rewards (default-to u0 (map-get? user-total-rewards sender)))
            (user-deposit (get-user-deposits sender))
        )
        ;; Guards
        (try! (check-reentrancy))
        (asserts! (not (var-get contract-paused)) err-contract-paused)
        (asserts! (> pending-rewards u0) err-zero-amount)
        
        (set-reentrancy-guard true)
        
        ;; Add pending rewards to accumulated
        (let
            (
                (new-total-rewards (+ accumulated-rewards pending-rewards))
            )
            (map-set user-total-rewards sender new-total-rewards)
            (map-set user-last-compound sender stacks-block-height)
            
            ;; Update total rewards distributed
            (var-set total-rewards-distributed (+ (var-get total-rewards-distributed) pending-rewards))
            
            (set-reentrancy-guard false)
            (ok pending-rewards)
        )
    )
)

;; Admin functions

(define-public (update-reward-rate (new-rate uint))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (var-set reward-rate new-rate)
        (ok true)
    )
)

(define-public (pause-contract (paused bool))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (var-set contract-paused paused)
        (ok true)
    )
)

(define-public (set-withdrawal-limit (limit uint))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (var-set daily-withdrawal-limit limit)
        (ok true)
    )
)

;; Initialize contract
(begin
    (var-set contract-paused false)
    (var-set daily-withdrawal-limit u0)
)