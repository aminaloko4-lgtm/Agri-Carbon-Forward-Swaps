;; Underperformance Slashing Contract
;; Slashing and buyer compensation on shortfall

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u300))
(define-constant err-unauthorized (err u301))
(define-constant err-invalid-amount (err u302))
(define-constant err-position-not-found (err u303))
(define-constant err-position-exists (err u304))
(define-constant err-already-slashed (err u305))
(define-constant err-no-shortfall (err u306))
(define-constant err-invalid-percentage (err u307))
(define-constant err-claim-exists (err u308))
(define-constant err-claim-not-found (err u309))

;; Data Variables
(define-data-var position-counter uint u0)
(define-data-var claim-counter uint u0)
(define-data-var base-slashing-rate uint u10)
(define-data-var severe-shortfall-threshold uint u20)
(define-data-var severe-slashing-rate uint u25)

;; Data Maps
(define-map performance-positions
  { position-id: uint }
  {
    seller: principal,
    buyer: principal,
    contracted-amount: uint,
    delivered-amount: uint,
    collateral-amount: uint,
    delivery-deadline: uint,
    status: (string-ascii 20),
    slashed: bool,
    slashing-amount: uint
  }
)

(define-map shortfall-records
  { position-id: uint }
  {
    shortfall-amount: uint,
    shortfall-percentage: uint,
    recorded-date: uint,
    verified: bool
  }
)

(define-map slashing-events
  { position-id: uint }
  {
    slashed-amount: uint,
    slashing-date: uint,
    slashing-rate: uint,
    compensation-paid: uint,
    executed-by: principal
  }
)

(define-map compensation-claims
  { claim-id: uint }
  {
    position-id: uint,
    claimant: principal,
    claim-amount: uint,
    claim-date: uint,
    status: (string-ascii 20),
    paid: bool
  }
)

(define-map participant-stats
  { participant: principal }
  {
    total-positions: uint,
    slashed-positions: uint,
    total-slashed-amount: uint,
    compensation-received: uint
  }
)

;; Public Functions

;; Create performance position
(define-public (create-position (buyer principal) (contracted-amount uint) (collateral-amount uint) (delivery-deadline uint))
  (let
    (
      (new-position-id (+ (var-get position-counter) u1))
    )
    (asserts! (> contracted-amount u0) err-invalid-amount)
    (asserts! (> collateral-amount u0) err-invalid-amount)
    (asserts! (> delivery-deadline stacks-block-height) err-invalid-amount)
    
    (map-set performance-positions
      { position-id: new-position-id }
      {
        seller: tx-sender,
        buyer: buyer,
        contracted-amount: contracted-amount,
        delivered-amount: u0,
        collateral-amount: collateral-amount,
        delivery-deadline: delivery-deadline,
        status: "active",
        slashed: false,
        slashing-amount: u0
      }
    )
    
    (var-set position-counter new-position-id)
    (unwrap-panic (update-participant-stats tx-sender u1 u0 u0 u0))
    (ok new-position-id)
  )
)

;; Record delivery
(define-public (record-delivery (position-id uint) (delivered-amount uint))
  (let
    (
      (position (unwrap! (map-get? performance-positions { position-id: position-id }) err-position-not-found))
    )
    (asserts! (is-eq tx-sender (get seller position)) err-unauthorized)
    (asserts! (is-eq (get status position) "active") err-unauthorized)
    (asserts! (<= delivered-amount (get contracted-amount position)) err-invalid-amount)
    
    (map-set performance-positions
      { position-id: position-id }
      (merge position {
        delivered-amount: delivered-amount,
        status: "delivered"
      })
    )
    
    (if (< delivered-amount (get contracted-amount position))
      (begin
        (try! (record-shortfall position-id))
        (ok true)
      )
      (ok true)
    )
  )
)

;; Record shortfall
(define-private (record-shortfall (position-id uint))
  (let
    (
      (position (unwrap! (map-get? performance-positions { position-id: position-id }) err-position-not-found))
      (shortfall (- (get contracted-amount position) (get delivered-amount position)))
      (shortfall-pct (/ (* shortfall u100) (get contracted-amount position)))
    )
    (map-set shortfall-records
      { position-id: position-id }
      {
        shortfall-amount: shortfall,
        shortfall-percentage: shortfall-pct,
        recorded-date: stacks-block-height,
        verified: false
      }
    )
    (ok true)
  )
)

;; Verify shortfall (by authorized party)
(define-public (verify-shortfall (position-id uint))
  (let
    (
      (shortfall (unwrap! (map-get? shortfall-records { position-id: position-id }) err-position-not-found))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (map-set shortfall-records
      { position-id: position-id }
      (merge shortfall { verified: true })
    )
    (ok true)
  )
)

;; Execute slashing
(define-public (execute-slashing (position-id uint))
  (let
    (
      (position (unwrap! (map-get? performance-positions { position-id: position-id }) err-position-not-found))
      (shortfall (unwrap! (map-get? shortfall-records { position-id: position-id }) err-position-not-found))
      (slashing-rate (if (>= (get shortfall-percentage shortfall) (var-get severe-shortfall-threshold))
        (var-get severe-slashing-rate)
        (var-get base-slashing-rate)
      ))
      (slashing-amount (/ (* (get collateral-amount position) slashing-rate) u100))
      (compensation (/ (* slashing-amount u95) u100))
    )
    (asserts! (get verified shortfall) err-unauthorized)
    (asserts! (not (get slashed position)) err-already-slashed)
    (asserts! (> (get shortfall-amount shortfall) u0) err-no-shortfall)
    
    (map-set slashing-events
      { position-id: position-id }
      {
        slashed-amount: slashing-amount,
        slashing-date: stacks-block-height,
        slashing-rate: slashing-rate,
        compensation-paid: compensation,
        executed-by: tx-sender
      }
    )
    
    (map-set performance-positions
      { position-id: position-id }
      (merge position {
        slashed: true,
        slashing-amount: slashing-amount,
        status: "slashed"
      })
    )
    
    (unwrap-panic (update-participant-stats (get seller position) u0 u1 slashing-amount u0))
    (ok slashing-amount)
  )
)

;; Submit compensation claim
(define-public (submit-compensation-claim (position-id uint) (claim-amount uint))
  (let
    (
      (new-claim-id (+ (var-get claim-counter) u1))
      (position (unwrap! (map-get? performance-positions { position-id: position-id }) err-position-not-found))
      (slashing (unwrap! (map-get? slashing-events { position-id: position-id }) err-position-not-found))
    )
    (asserts! (is-eq tx-sender (get buyer position)) err-unauthorized)
    (asserts! (get slashed position) err-unauthorized)
    (asserts! (<= claim-amount (get compensation-paid slashing)) err-invalid-amount)
    
    (map-set compensation-claims
      { claim-id: new-claim-id }
      {
        position-id: position-id,
        claimant: tx-sender,
        claim-amount: claim-amount,
        claim-date: stacks-block-height,
        status: "pending",
        paid: false
      }
    )
    
    (var-set claim-counter new-claim-id)
    (ok new-claim-id)
  )
)

;; Approve and pay compensation
(define-public (approve-compensation (claim-id uint))
  (let
    (
      (claim (unwrap! (map-get? compensation-claims { claim-id: claim-id }) err-claim-not-found))
      (position (unwrap! (map-get? performance-positions { position-id: (get position-id claim) }) err-position-not-found))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (not (get paid claim)) err-claim-exists)
    
    (map-set compensation-claims
      { claim-id: claim-id }
      (merge claim {
        status: "approved",
        paid: true
      })
    )
    
    (unwrap-panic (update-participant-stats (get claimant claim) u0 u0 u0 (get claim-amount claim)))
    (ok true)
  )
)

;; Reject compensation claim
(define-public (reject-compensation (claim-id uint))
  (let
    (
      (claim (unwrap! (map-get? compensation-claims { claim-id: claim-id }) err-claim-not-found))
    )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (not (get paid claim)) err-claim-exists)
    
    (map-set compensation-claims
      { claim-id: claim-id }
      (merge claim { status: "rejected" })
    )
    (ok true)
  )
)

;; Update participant stats
(define-private (update-participant-stats (participant principal) (positions-delta uint) (slashed-delta uint) (slashed-amount-delta uint) (compensation-delta uint))
  (let
    (
      (current-stats (default-to
        { total-positions: u0, slashed-positions: u0, total-slashed-amount: u0, compensation-received: u0 }
        (map-get? participant-stats { participant: participant })
      ))
    )
    (map-set participant-stats
      { participant: participant }
      {
        total-positions: (+ (get total-positions current-stats) positions-delta),
        slashed-positions: (+ (get slashed-positions current-stats) slashed-delta),
        total-slashed-amount: (+ (get total-slashed-amount current-stats) slashed-amount-delta),
        compensation-received: (+ (get compensation-received current-stats) compensation-delta)
      }
    )
    (ok true)
  )
)

;; Set base slashing rate
(define-public (set-base-slashing-rate (new-rate uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (<= new-rate u100) err-invalid-percentage)
    (var-set base-slashing-rate new-rate)
    (ok true)
  )
)

;; Set severe slashing rate
(define-public (set-severe-slashing-rate (new-rate uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (<= new-rate u100) err-invalid-percentage)
    (var-set severe-slashing-rate new-rate)
    (ok true)
  )
)

;; Set severe shortfall threshold
(define-public (set-severe-threshold (new-threshold uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (<= new-threshold u100) err-invalid-percentage)
    (var-set severe-shortfall-threshold new-threshold)
    (ok true)
  )
)

;; Read-only Functions

;; Get performance position
(define-read-only (get-position (position-id uint))
  (map-get? performance-positions { position-id: position-id })
)

;; Get shortfall record
(define-read-only (get-shortfall (position-id uint))
  (map-get? shortfall-records { position-id: position-id })
)

;; Get slashing event
(define-read-only (get-slashing-event (position-id uint))
  (map-get? slashing-events { position-id: position-id })
)

;; Get compensation claim
(define-read-only (get-claim (claim-id uint))
  (map-get? compensation-claims { claim-id: claim-id })
)

;; Get participant stats
(define-read-only (get-participant-stats (participant principal))
  (map-get? participant-stats { participant: participant })
)

;; Get position counter
(define-read-only (get-position-counter)
  (ok (var-get position-counter))
)

;; Get claim counter
(define-read-only (get-claim-counter)
  (ok (var-get claim-counter))
)

;; Get base slashing rate
(define-read-only (get-base-slashing-rate)
  (ok (var-get base-slashing-rate))
)

;; Get severe slashing rate
(define-read-only (get-severe-slashing-rate)
  (ok (var-get severe-slashing-rate))
)

;; Get severe shortfall threshold
(define-read-only (get-severe-threshold)
  (ok (var-get severe-shortfall-threshold))
)

;; title: underperformance-slashing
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

