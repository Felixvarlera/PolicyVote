;; title: PolicyVote
;; version: 1.0.0
;; summary: Community voting protocol for content policy decisions
;; description: Transparent dispute resolution and stake-weighted moderation enforcement mechanisms

;; constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-already-exists (err u102))
(define-constant err-unauthorized (err u103))
(define-constant err-invalid-vote (err u104))
(define-constant err-voting-closed (err u105))
(define-constant err-voting-active (err u106))
(define-constant err-insufficient-stake (err u107))
(define-constant err-already-voted (err u108))
(define-constant err-dispute-not-found (err u109))
(define-constant err-invalid-status (err u110))

;; Minimum stake required to create a proposal (in micro-STX)
(define-constant min-proposal-stake u1000000)

;; Minimum stake required to vote (in micro-STX)
(define-constant min-vote-stake u100000)

;; Voting period duration in blocks
(define-constant voting-period u1440) ;; ~10 days assuming 10-min blocks

;; data vars
(define-data-var proposal-nonce uint u0)
(define-data-var dispute-nonce uint u0)

;; data maps

;; Policy proposals
(define-map proposals
  uint
  {
    proposer: principal,
    title: (string-ascii 100),
    description: (string-ascii 500),
    created-at: uint,
    voting-ends-at: uint,
    yes-votes: uint,
    no-votes: uint,
    status: (string-ascii 20), ;; "active", "passed", "rejected", "disputed"
    stake-required: uint
  }
)

;; Track votes for each proposal
(define-map votes
  { proposal-id: uint, voter: principal }
  {
    vote: bool, ;; true = yes, false = no
    stake: uint,
    voted-at: uint
  }
)

;; Track voter stakes (global reputation)
(define-map voter-stakes
  principal
  { total-stake: uint }
)

;; Disputes for proposals
(define-map disputes
  uint
  {
    proposal-id: uint,
    disputer: principal,
    reason: (string-ascii 500),
    created-at: uint,
    resolved: bool,
    resolution: (optional (string-ascii 500))
  }
)

;; Moderator permissions
(define-map moderators
  principal
  { active: bool, appointed-at: uint }
)

;; public functions

;; Add stake to voter's reputation
(define-public (add-stake (amount uint))
  (let
    (
      (current-stake (default-to { total-stake: u0 } (map-get? voter-stakes tx-sender)))
    )
    (ok (map-set voter-stakes tx-sender
      { total-stake: (+ (get total-stake current-stake) amount) }))
  )
)

;; Withdraw stake from voter's reputation
(define-public (withdraw-stake (amount uint))
  (let
    (
      (current-stake (unwrap! (map-get? voter-stakes tx-sender) err-not-found))
    )
    (asserts! (>= (get total-stake current-stake) amount) err-insufficient-stake)
    (ok (map-set voter-stakes tx-sender
      { total-stake: (- (get total-stake current-stake) amount) }))
  )
)

;; Create a new policy proposal
(define-public (create-proposal (title (string-ascii 100)) (description (string-ascii 500)))
  (let
    (
      (proposal-id (+ (var-get proposal-nonce) u1))
      (voter-stake (default-to { total-stake: u0 } (map-get? voter-stakes tx-sender)))
      (current-height stacks-block-height)
    )
    (asserts! (>= (get total-stake voter-stake) min-proposal-stake) err-insufficient-stake)
    (map-set proposals proposal-id
      {
        proposer: tx-sender,
        title: title,
        description: description,
        created-at: current-height,
        voting-ends-at: (+ current-height voting-period),
        yes-votes: u0,
        no-votes: u0,
        status: "active",
        stake-required: min-vote-stake
      }
    )
    (var-set proposal-nonce proposal-id)
    (ok proposal-id)
  )
)

;; Cast a vote on a proposal (stake-weighted)
(define-public (cast-vote (proposal-id uint) (vote-yes bool))
  (let
    (
      (proposal (unwrap! (map-get? proposals proposal-id) err-not-found))
      (voter-stake (unwrap! (map-get? voter-stakes tx-sender) err-insufficient-stake))
      (existing-vote (map-get? votes { proposal-id: proposal-id, voter: tx-sender }))
      (stake-amount (get total-stake voter-stake))
      (current-height stacks-block-height)
    )
    ;; Validations
    (asserts! (is-none existing-vote) err-already-voted)
    (asserts! (>= stake-amount (get stake-required proposal)) err-insufficient-stake)
    (asserts! (is-eq (get status proposal) "active") err-voting-closed)
    (asserts! (< current-height (get voting-ends-at proposal)) err-voting-closed)

    ;; Record the vote
    (map-set votes
      { proposal-id: proposal-id, voter: tx-sender }
      { vote: vote-yes, stake: stake-amount, voted-at: current-height }
    )

    ;; Update vote tallies (stake-weighted)
    (map-set proposals proposal-id
      (merge proposal
        (if vote-yes
          { yes-votes: (+ (get yes-votes proposal) stake-amount), no-votes: (get no-votes proposal) }
          { yes-votes: (get yes-votes proposal), no-votes: (+ (get no-votes proposal) stake-amount) }
        )
      )
    )
    (ok true)
  )
)

;; Finalize a proposal after voting period ends
(define-public (finalize-proposal (proposal-id uint))
  (let
    (
      (proposal (unwrap! (map-get? proposals proposal-id) err-not-found))
    )
    (asserts! (is-eq (get status proposal) "active") err-invalid-status)
    (asserts! (>= stacks-block-height (get voting-ends-at proposal)) err-voting-active)

    ;; Determine outcome based on stake-weighted votes
    (let
      (
        (new-status (if (> (get yes-votes proposal) (get no-votes proposal))
                       "passed"
                       "rejected"))
      )
      (ok (map-set proposals proposal-id
        (merge proposal { status: new-status })
      ))
    )
  )
)

;; Create a dispute for a proposal
(define-public (create-dispute (proposal-id uint) (reason (string-ascii 500)))
  (let
    (
      (proposal (unwrap! (map-get? proposals proposal-id) err-not-found))
      (dispute-id (+ (var-get dispute-nonce) u1))
      (voter-stake (default-to { total-stake: u0 } (map-get? voter-stakes tx-sender)))
    )
    (asserts! (>= (get total-stake voter-stake) min-vote-stake) err-insufficient-stake)
    (asserts! (or (is-eq (get status proposal) "passed")
                  (is-eq (get status proposal) "rejected"))
              err-invalid-status)

    (map-set disputes dispute-id
      {
        proposal-id: proposal-id,
        disputer: tx-sender,
        reason: reason,
        created-at: stacks-block-height,
        resolved: false,
        resolution: none
      }
    )

    ;; Mark proposal as disputed
    (map-set proposals proposal-id
      (merge proposal { status: "disputed" })
    )

    (var-set dispute-nonce dispute-id)
    (ok dispute-id)
  )
)

;; Resolve a dispute (moderator only)
(define-public (resolve-dispute (dispute-id uint) (resolution (string-ascii 500)) (uphold-proposal bool))
  (let
    (
      (dispute (unwrap! (map-get? disputes dispute-id) err-dispute-not-found))
      (moderator-status (unwrap! (map-get? moderators tx-sender) err-unauthorized))
      (proposal (unwrap! (map-get? proposals (get proposal-id dispute)) err-not-found))
    )
    (asserts! (get active moderator-status) err-unauthorized)
    (asserts! (not (get resolved dispute)) err-invalid-status)

    ;; Update dispute
    (map-set disputes dispute-id
      (merge dispute
        {
          resolved: true,
          resolution: (some resolution)
        }
      )
    )

    ;; Update proposal status based on resolution
    (let
      (
        (new-status (if uphold-proposal
                       (if (> (get yes-votes proposal) (get no-votes proposal))
                         "passed"
                         "rejected")
                       "rejected"))
      )
      (ok (map-set proposals (get proposal-id dispute)
        (merge proposal { status: new-status })
      ))
    )
  )
)

;; Appoint a moderator (contract owner only)
(define-public (appoint-moderator (moderator principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set moderators moderator
      { active: true, appointed-at: stacks-block-height }
    ))
  )
)

;; Remove a moderator (contract owner only)
(define-public (remove-moderator (moderator principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (ok (map-set moderators moderator
      { active: false, appointed-at: stacks-block-height }
    ))
  )
)

;; read only functions

;; Get proposal details
(define-read-only (get-proposal (proposal-id uint))
  (ok (map-get? proposals proposal-id))
)

;; Get vote details
(define-read-only (get-vote (proposal-id uint) (voter principal))
  (ok (map-get? votes { proposal-id: proposal-id, voter: voter }))
)

;; Get voter stake
(define-read-only (get-voter-stake (voter principal))
  (ok (map-get? voter-stakes voter))
)

;; Get dispute details
(define-read-only (get-dispute (dispute-id uint))
  (ok (map-get? disputes dispute-id))
)

;; Check if address is a moderator
(define-read-only (is-moderator (address principal))
  (match (map-get? moderators address)
    moderator-status (ok (get active moderator-status))
    (ok false)
  )
)

;; Get proposal result
(define-read-only (get-proposal-result (proposal-id uint))
  (match (map-get? proposals proposal-id)
    proposal (ok {
      status: (get status proposal),
      yes-votes: (get yes-votes proposal),
      no-votes: (get no-votes proposal),
      total-votes: (+ (get yes-votes proposal) (get no-votes proposal)),
      passed: (> (get yes-votes proposal) (get no-votes proposal))
    })
    err-not-found
  )
)

;; Get current proposal count
(define-read-only (get-proposal-count)
  (ok (var-get proposal-nonce))
)

;; Get current dispute count
(define-read-only (get-dispute-count)
  (ok (var-get dispute-nonce))
)

;; Check if voting is still active
(define-read-only (is-voting-active (proposal-id uint))
  (match (map-get? proposals proposal-id)
    proposal (ok (and
      (is-eq (get status proposal) "active")
      (< stacks-block-height (get voting-ends-at proposal))
    ))
    err-not-found
  )
)
