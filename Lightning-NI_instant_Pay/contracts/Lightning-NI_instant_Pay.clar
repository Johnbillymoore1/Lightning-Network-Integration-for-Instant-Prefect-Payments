;; Lightning Network Integration Smart Contract
;; Enables instant payments through payment channels without block height dependency

;; Constants
(define-constant CONTRACT_OWNER tx-sender)
(define-constant ERR_UNAUTHORIZED (err u401))
(define-constant ERR_INVALID_AMOUNT (err u402))
(define-constant ERR_CHANNEL_NOT_FOUND (err u403))
(define-constant ERR_INSUFFICIENT_BALANCE (err u404))
(define-constant ERR_CHANNEL_CLOSED (err u405))
(define-constant ERR_INVALID_SIGNATURE (err u406))
(define-constant ERR_TIMEOUT_NOT_REACHED (err u407))
(define-constant ERR_ALREADY_SETTLED (err u408))
(define-constant ERR_INVALID_PREIMAGE (err u409))

;; Data structures
(define-map payment-channels
  { channel-id: (buff 32) }
  {
    party-a: principal,
    party-b: principal,
    balance-a: uint,
    balance-b: uint,
    total-capacity: uint,
    nonce: uint,
    timeout-timestamp: uint,
    status: (string-ascii 20),
    commitment-hash: (optional (buff 32))
  }
)

(define-map payment-states
  { channel-id: (buff 32), payment-id: (buff 32) }
  {
    sender: principal,
    receiver: principal,
    amount: uint,
    payment-hash: (buff 32),
    preimage: (optional (buff 32)),
    expiry-timestamp: uint,
    status: (string-ascii 20)
  }
)

(define-map channel-commitments
  { channel-id: (buff 32), commitment-id: (buff 32) }
  {
    balance-a: uint,
    balance-b: uint,
    nonce: uint,
    signature-a: (optional (buff 65)),
    signature-b: (optional (buff 65)),
    timestamp: uint
  }
)

;; Data variables
(define-data-var next-channel-nonce uint u0)
(define-data-var contract-fee-rate uint u100) ;; 1% = 100 basis points

;; Helper functions
(define-private (generate-channel-id (party-a principal) (party-b principal) (nonce uint))
  (let (
    (party-a-bytes (unwrap-panic (to-consensus-buff? party-a)))
    (party-b-bytes (unwrap-panic (to-consensus-buff? party-b)))
    (nonce-bytes (unwrap-panic (to-consensus-buff? nonce)))
  )
    (sha256 (concat (concat party-a-bytes party-b-bytes) nonce-bytes))
  )
)

(define-private (is-channel-participant (channel-id (buff 32)) (participant principal))
  (match (map-get? payment-channels { channel-id: channel-id })
    channel-data 
    (or (is-eq participant (get party-a channel-data))
        (is-eq participant (get party-b channel-data)))
    false
  )
)

(define-private (calculate-fee (amount uint))
  (/ (* amount (var-get contract-fee-rate)) u10000)
)

(define-private (get-current-timestamp)
  ;; Since block-height is not available, we use burn-block-height as timestamp proxy
  ;; In production, this would be replaced with actual timestamp mechanism
  burn-block-height
)

;; Public functions

;; Open a new payment channel
(define-public (open-channel 
  (party-b principal) 
  (initial-balance-a uint) 
  (initial-balance-b uint)
  (timeout-duration uint))
  (let (
    (channel-nonce (var-get next-channel-nonce))
    (channel-id (generate-channel-id tx-sender party-b channel-nonce))
    (total-balance (+ initial-balance-a initial-balance-b))
    (current-time (get-current-timestamp))
  )
    ;; Validate inputs
    (asserts! (> initial-balance-a u0) ERR_INVALID_AMOUNT)
    (asserts! (> initial-balance-b u0) ERR_INVALID_AMOUNT)
    (asserts! (not (is-eq tx-sender party-b)) ERR_UNAUTHORIZED)
    
    ;; Transfer STX to contract for channel funding
    (try! (stx-transfer? initial-balance-a tx-sender (as-contract tx-sender)))
    (try! (stx-transfer? initial-balance-b party-b (as-contract tx-sender)))
    
    ;; Create channel
    (map-set payment-channels
      { channel-id: channel-id }
      {
        party-a: tx-sender,
        party-b: party-b,
        balance-a: initial-balance-a,
        balance-b: initial-balance-b,
        total-capacity: total-balance,
        nonce: u0,
        timeout-timestamp: (+ current-time timeout-duration),
        status: "open",
        commitment-hash: none
      }
    )
    
    ;; Update channel nonce
    (var-set next-channel-nonce (+ channel-nonce u1))
    
    (ok channel-id)
  )
)

;; Create a commitment for channel state update
(define-public (create-commitment
  (channel-id (buff 32))
  (new-balance-a uint)
  (new-balance-b uint)
  (signature (buff 65)))
  (let (
    (channel-data (unwrap! (map-get? payment-channels { channel-id: channel-id }) ERR_CHANNEL_NOT_FOUND))
    (current-nonce (get nonce channel-data))
    (nonce-bytes (unwrap-panic (to-consensus-buff? current-nonce)))
    (commitment-id (sha256 (concat channel-id nonce-bytes)))
  )
    ;; Validate channel participant
    (asserts! (is-channel-participant channel-id tx-sender) ERR_UNAUTHORIZED)
    
    ;; Validate balances
    (asserts! (is-eq (+ new-balance-a new-balance-b) (get total-capacity channel-data)) ERR_INVALID_AMOUNT)
    
    ;; Validate channel is open
    (asserts! (is-eq (get status channel-data) "open") ERR_CHANNEL_CLOSED)
    
    ;; Store commitment
    (map-set channel-commitments
      { channel-id: channel-id, commitment-id: commitment-id }
      {
        balance-a: new-balance-a,
        balance-b: new-balance-b,
        nonce: (+ current-nonce u1),
        signature-a: (if (is-eq tx-sender (get party-a channel-data)) 
                       (some signature) 
                       none),
        signature-b: (if (is-eq tx-sender (get party-b channel-data)) 
                       (some signature) 
                       none),
        timestamp: (get-current-timestamp)
      }
    )
    
    (ok commitment-id)
  )
)

;; Initiate a Lightning payment
(define-public (initiate-payment
  (channel-id (buff 32))
  (receiver principal)
  (amount uint)
  (payment-hash (buff 32))
  (expiry-duration uint))
  (let (
    (channel-data (unwrap! (map-get? payment-channels { channel-id: channel-id }) ERR_CHANNEL_NOT_FOUND))
    (sender-bytes (unwrap-panic (to-consensus-buff? tx-sender)))
    (payment-id (sha256 (concat payment-hash sender-bytes)))
    (sender-balance (if (is-eq tx-sender (get party-a channel-data))
                      (get balance-a channel-data)
                      (get balance-b channel-data)))
  )
    ;; Validate channel participant
    (asserts! (is-channel-participant channel-id tx-sender) ERR_UNAUTHORIZED)
    
    ;; Validate channel is open
    (asserts! (is-eq (get status channel-data) "open") ERR_CHANNEL_CLOSED)
    
    ;; Check sufficient balance
    (asserts! (>= sender-balance amount) ERR_INSUFFICIENT_BALANCE)
    
    ;; Create payment state
    (map-set payment-states
      { channel-id: channel-id, payment-id: payment-id }
      {
        sender: tx-sender,
        receiver: receiver,
        amount: amount,
        payment-hash: payment-hash,
        preimage: none,
        expiry-timestamp: (+ (get-current-timestamp) expiry-duration),
        status: "pending"
      }
    )
    
    (ok payment-id)
  )
)

;; Fulfill payment with preimage
(define-public (fulfill-payment
  (channel-id (buff 32))
  (payment-id (buff 32))
  (preimage (buff 32)))
  (let (
    (payment-data (unwrap! (map-get? payment-states { channel-id: channel-id, payment-id: payment-id }) ERR_CHANNEL_NOT_FOUND))
    (channel-data (unwrap! (map-get? payment-channels { channel-id: channel-id }) ERR_CHANNEL_NOT_FOUND))
    (payment-amount (get amount payment-data))
    (fee-amount (calculate-fee payment-amount))
    (net-amount (- payment-amount fee-amount))
  )
    ;; Validate preimage matches hash
    (asserts! (is-eq (sha256 preimage) (get payment-hash payment-data)) ERR_INVALID_PREIMAGE)
    
    ;; Validate payment not expired
    (asserts! (< (get-current-timestamp) (get expiry-timestamp payment-data)) ERR_TIMEOUT_NOT_REACHED)
    
    ;; Validate payment is pending
    (asserts! (is-eq (get status payment-data) "pending") ERR_ALREADY_SETTLED)
    
    ;; Update payment state
    (map-set payment-states
      { channel-id: channel-id, payment-id: payment-id }
      (merge payment-data {
        preimage: (some preimage),
        status: "fulfilled"
      })
    )
    
    ;; Update channel balances
    (let (
      (sender (get sender payment-data))
      (receiver (get receiver payment-data))
      (is-sender-party-a (is-eq sender (get party-a channel-data)))
      (new-balance-a (if is-sender-party-a
                       (- (get balance-a channel-data) payment-amount)
                       (+ (get balance-a channel-data) net-amount)))
      (new-balance-b (if is-sender-party-a
                       (+ (get balance-b channel-data) net-amount)
                       (- (get balance-b channel-data) payment-amount)))
    )
      (map-set payment-channels
        { channel-id: channel-id }
        (merge channel-data {
          balance-a: new-balance-a,
          balance-b: new-balance-b,
          nonce: (+ (get nonce channel-data) u1)
        })
      )
    )
    
    (ok true)
  )
)

;; Close channel cooperatively
(define-public (close-channel
  (channel-id (buff 32))
  (final-balance-a uint)
  (final-balance-b uint)
  (signature-a (buff 65))
  (signature-b (buff 65)))
  (let (
    (channel-data (unwrap! (map-get? payment-channels { channel-id: channel-id }) ERR_CHANNEL_NOT_FOUND))
  )
    ;; Validate channel participant
    (asserts! (is-channel-participant channel-id tx-sender) ERR_UNAUTHORIZED)
    
    ;; Validate channel is open
    (asserts! (is-eq (get status channel-data) "open") ERR_CHANNEL_CLOSED)
    
    ;; Validate final balances sum correctly
    (asserts! (is-eq (+ final-balance-a final-balance-b) (get total-capacity channel-data)) ERR_INVALID_AMOUNT)
    
    ;; Update channel status to closed
    (map-set payment-channels
      { channel-id: channel-id }
      (merge channel-data {
        balance-a: final-balance-a,
        balance-b: final-balance-b,
        status: "closed"
      })
    )
    
    ;; Transfer final balances back to parties
    (try! (as-contract (stx-transfer? final-balance-a tx-sender (get party-a channel-data))))
    (try! (as-contract (stx-transfer? final-balance-b tx-sender (get party-b channel-data))))
    
    (ok true)
  )
)

;; Force close channel after timeout
(define-public (force-close-channel (channel-id (buff 32)))
  (let (
    (channel-data (unwrap! (map-get? payment-channels { channel-id: channel-id }) ERR_CHANNEL_NOT_FOUND))
    (current-time (get-current-timestamp))
  )
    ;; Validate channel participant
    (asserts! (is-channel-participant channel-id tx-sender) ERR_UNAUTHORIZED)
    
    ;; Validate timeout reached
    (asserts! (>= current-time (get timeout-timestamp channel-data)) ERR_TIMEOUT_NOT_REACHED)
    
    ;; Update channel status
    (map-set payment-channels
      { channel-id: channel-id }
      (merge channel-data { status: "force-closed" })
    )
    
    ;; Return current balances to parties
    (try! (as-contract (stx-transfer? (get balance-a channel-data) tx-sender (get party-a channel-data))))
    (try! (as-contract (stx-transfer? (get balance-b channel-data) tx-sender (get party-b channel-data))))
    
    (ok true)
  )
)

;; Read-only functions

(define-read-only (get-channel-info (channel-id (buff 32)))
  (map-get? payment-channels { channel-id: channel-id })
)

(define-read-only (get-payment-info (channel-id (buff 32)) (payment-id (buff 32)))
  (map-get? payment-states { channel-id: channel-id, payment-id: payment-id })
)

(define-read-only (get-commitment-info (channel-id (buff 32)) (commitment-id (buff 32)))
  (map-get? channel-commitments { channel-id: channel-id, commitment-id: commitment-id })
)

(define-read-only (get-contract-fee-rate)
  (var-get contract-fee-rate)
)

;; Admin functions (only contract owner)

(define-public (set-fee-rate (new-rate uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_UNAUTHORIZED)
    (asserts! (<= new-rate u1000) ERR_INVALID_AMOUNT) ;; Max 10%
    (var-set contract-fee-rate new-rate)
    (ok true)
  )
)