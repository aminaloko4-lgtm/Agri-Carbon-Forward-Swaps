;; Forward Swap Contract
;; Delivery-versus-payment with collateral rules

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u200))
(define-constant err-unauthorized (err u201))
(define-constant err-invalid-amount (err u202))
(define-constant err-swap-not-found (err u203))
(define-constant err-swap-exists (err u204))
(define-constant err-insufficient-collateral (err u205))
(define-constant err-swap-expired (err u206))
(define-constant err-swap-not-expired (err u207))
(define-constant err-already-settled (err u208))
(define-constant err-invalid-status (err u209))
(define-constant err-collateral-locked (err u210))

;; Data Variables
(define-data-var swap-counter uint u0)
(define-data-var minimum-collateral-percent uint u20)
(define-data-var platform-fee-percent uint u2)

;; Data Maps
(define-map forward-swaps
  { swap-id: uint }
  {
    seller: principal,
    buyer: principal,
    carbon-credits: uint,
    price-per-credit: uint,
    total-value: uint,
    delivery-date: uint,
    creation-date: uint,
    status: (string-ascii 20),
    seller-collateral: uint,
    buyer-collateral: uint,
    settled: bool
  }
)

(define-map collateral-deposits
  { swap-id: uint, participant: principal }
  {
    amount: uint,
    locked: bool,
    deposit-date: uint
  }
)

(define-map participant-positions
  { participant: principal }
  {
    active-swaps: uint,
    total-collateral-locked: uint,
    completed-swaps: uint
  }
)

(define-map swap-settlements
  { swap-id: uint }
  {
    settlement-date: uint,
    delivered-credits: uint,
    payment-amount: uint,
    platform-fee: uint,
    settled-by: principal
  }
)

;; Public Functions

;; Create a new forward swap
(define-public (create-swap (buyer principal) (carbon-credits uint) (price-per-credit uint) (delivery-date uint))
  (let
    (
      (new-swap-id (+ (var-get swap-counter) u1))
      (total-value (* carbon-credits price-per-credit))
      (required-seller-collateral (/ (* total-value (var-get minimum-collateral-percent)) u100))
      (required-buyer-collateral (/ (* total-value (var-get minimum-collateral-percent)) u100))
    )
    (asserts! (> carbon-credits u0) err-invalid-amount)
    (asserts! (> price-per-credit u0) err-invalid-amount)
    (asserts! (> delivery-date stacks-block-height) err-swap-expired)
    
    (map-set forward-swaps
      { swap-id: new-swap-id }
      {
        seller: tx-sender,
        buyer: buyer,
        carbon-credits: carbon-credits,
        price-per-credit: price-per-credit,
        total-value: total-value,
        delivery-date: delivery-date,
        creation-date: stacks-block-height,
        status: "pending",
        seller-collateral: required-seller-collateral,
        buyer-collateral: required-buyer-collateral,
        settled: false
      }
    )
    
    (var-set swap-counter new-swap-id)
    (unwrap-panic (update-participant-position tx-sender u1 u0))
    (unwrap-panic (update-participant-position buyer u1 u0))
    (ok new-swap-id)
  )
)

;; Deposit collateral
(define-public (deposit-collateral (swap-id uint) (amount uint))
  (let
    (
      (swap (unwrap! (map-get? forward-swaps { swap-id: swap-id }) err-swap-not-found))
      (is-seller (is-eq tx-sender (get seller swap)))
      (is-buyer (is-eq tx-sender (get buyer swap)))
      (required-amount (if is-seller (get seller-collateral swap) (get buyer-collateral swap)))
    )
    (asserts! (or is-seller is-buyer) err-unauthorized)
    (asserts! (is-eq (get status swap) "pending") err-invalid-status)
    (asserts! (>= amount required-amount) err-insufficient-collateral)
    
    (map-set collateral-deposits
      { swap-id: swap-id, participant: tx-sender }
      {
        amount: amount,
        locked: true,
        deposit-date: stacks-block-height
      }
    )
    
    (unwrap-panic (update-participant-position tx-sender u0 amount))
    (try! (check-and-activate-swap swap-id))
    (ok true)
  )
)

;; Check if both parties deposited collateral and activate swap
(define-private (check-and-activate-swap (swap-id uint))
  (let
    (
      (swap (unwrap! (map-get? forward-swaps { swap-id: swap-id }) err-swap-not-found))
      (seller-deposit (map-get? collateral-deposits { swap-id: swap-id, participant: (get seller swap) }))
      (buyer-deposit (map-get? collateral-deposits { swap-id: swap-id, participant: (get buyer swap) }))
    )
    (if (and (is-some seller-deposit) (is-some buyer-deposit))
      (begin
        (map-set forward-swaps
          { swap-id: swap-id }
          (merge swap { status: "active" })
        )
        (ok true)
      )
      (ok false)
    )
  )
)

;; Settle swap with delivery-versus-payment
(define-public (settle-swap (swap-id uint) (delivered-credits uint))
  (let
    (
      (swap (unwrap! (map-get? forward-swaps { swap-id: swap-id }) err-swap-not-found))
      (payment-amount (* delivered-credits (get price-per-credit swap)))
      (platform-fee (/ (* payment-amount (var-get platform-fee-percent)) u100))
    )
    (asserts! (is-eq tx-sender (get seller swap)) err-unauthorized)
    (asserts! (is-eq (get status swap) "active") err-invalid-status)
    (asserts! (>= stacks-block-height (get delivery-date swap)) err-swap-not-expired)
    (asserts! (not (get settled swap)) err-already-settled)
    (asserts! (<= delivered-credits (get carbon-credits swap)) err-invalid-amount)
    
    (map-set swap-settlements
      { swap-id: swap-id }
      {
        settlement-date: stacks-block-height,
        delivered-credits: delivered-credits,
        payment-amount: payment-amount,
        platform-fee: platform-fee,
        settled-by: tx-sender
      }
    )
    
    (map-set forward-swaps
      { swap-id: swap-id }
      (merge swap {
        status: "settled",
        settled: true
      })
    )
    
    (try! (release-collateral swap-id (get seller swap)))
    (try! (release-collateral swap-id (get buyer swap)))
    (unwrap-panic (update-completed-swaps (get seller swap)))
    (unwrap-panic (update-completed-swaps (get buyer swap)))
    (ok true)
  )
)

;; Release collateral after settlement
(define-private (release-collateral (swap-id uint) (participant principal))
  (let
    (
      (deposit (unwrap! (map-get? collateral-deposits { swap-id: swap-id, participant: participant }) err-swap-not-found))
    )
    (map-set collateral-deposits
      { swap-id: swap-id, participant: participant }
      (merge deposit { locked: false })
    )
    (unwrap-panic (update-participant-position participant u0 (- u0 (get amount deposit))))
    (ok true)
  )
)

;; Cancel swap before activation
(define-public (cancel-swap (swap-id uint))
  (let
    (
      (swap (unwrap! (map-get? forward-swaps { swap-id: swap-id }) err-swap-not-found))
    )
    (asserts! (or (is-eq tx-sender (get seller swap)) (is-eq tx-sender (get buyer swap))) err-unauthorized)
    (asserts! (is-eq (get status swap) "pending") err-invalid-status)
    
    (map-set forward-swaps
      { swap-id: swap-id }
      (merge swap { status: "cancelled" })
    )
    
    (unwrap-panic (update-participant-position (get seller swap) (- u0 u1) u0))
    (unwrap-panic (update-participant-position (get buyer swap) (- u0 u1) u0))
    (ok true)
  )
)

;; Update participant position
(define-private (update-participant-position (participant principal) (swap-delta uint) (collateral-delta uint))
  (let
    (
      (current-position (default-to
        { active-swaps: u0, total-collateral-locked: u0, completed-swaps: u0 }
        (map-get? participant-positions { participant: participant })
      ))
    )
    (map-set participant-positions
      { participant: participant }
      {
        active-swaps: (+ (get active-swaps current-position) swap-delta),
        total-collateral-locked: (+ (get total-collateral-locked current-position) collateral-delta),
        completed-swaps: (get completed-swaps current-position)
      }
    )
    (ok true)
  )
)

;; Update completed swaps counter
(define-private (update-completed-swaps (participant principal))
  (let
    (
      (current-position (default-to
        { active-swaps: u0, total-collateral-locked: u0, completed-swaps: u0 }
        (map-get? participant-positions { participant: participant })
      ))
    )
    (map-set participant-positions
      { participant: participant }
      (merge current-position {
        active-swaps: (- (get active-swaps current-position) u1),
        completed-swaps: (+ (get completed-swaps current-position) u1)
      })
    )
    (ok true)
  )
)

;; Set minimum collateral percentage
(define-public (set-minimum-collateral (new-percent uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (<= new-percent u100) err-invalid-amount)
    (var-set minimum-collateral-percent new-percent)
    (ok true)
  )
)

;; Set platform fee percentage
(define-public (set-platform-fee (new-percent uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (<= new-percent u10) err-invalid-amount)
    (var-set platform-fee-percent new-percent)
    (ok true)
  )
)

;; Read-only Functions

;; Get swap details
(define-read-only (get-swap (swap-id uint))
  (map-get? forward-swaps { swap-id: swap-id })
)

;; Get collateral deposit
(define-read-only (get-collateral (swap-id uint) (participant principal))
  (map-get? collateral-deposits { swap-id: swap-id, participant: participant })
)

;; Get participant position
(define-read-only (get-participant-position (participant principal))
  (map-get? participant-positions { participant: participant })
)

;; Get settlement details
(define-read-only (get-settlement (swap-id uint))
  (map-get? swap-settlements { swap-id: swap-id })
)

;; Get swap counter
(define-read-only (get-swap-counter)
  (ok (var-get swap-counter))
)

;; Get minimum collateral percentage
(define-read-only (get-minimum-collateral-percent)
  (ok (var-get minimum-collateral-percent))
)

;; Get platform fee percentage
(define-read-only (get-platform-fee-percent)
  (ok (var-get platform-fee-percent))
)

;; title: forward-swap
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

