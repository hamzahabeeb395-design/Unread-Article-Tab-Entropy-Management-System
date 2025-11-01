;; Read-It-Later to Never-Read Transpiler Contract
;; Compiles saved links into tidy guilt metrics with temporal tracking

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u200))
(define-constant err-not-found (err u201))
(define-constant err-invalid-input (err u202))
(define-constant err-already-exists (err u203))
(define-constant err-unauthorized (err u204))
(define-constant err-queue-full (err u205))

;; Guilt coefficient thresholds
(define-constant guilt-threshold-low u30)
(define-constant guilt-threshold-medium u60)
(define-constant guilt-threshold-high u90)
(define-constant max-queue-size u500)

;; Data Variables
(define-data-var total-saved-articles uint u0)
(define-data-var total-read-articles uint u0)
(define-data-var global-guilt-index uint u0)
(define-data-var never-read-percentage uint u0)

;; Data Maps

;; Store saved articles
(define-map saved-articles
  { user: principal, article-id: uint }
  {
    url-hash: (buff 32),
    title: (string-utf8 256),
    saved-at: uint,
    read-at: (optional uint),
    category: (string-ascii 50),
    priority: uint,
    is-read: bool
  }
)

;; Track user article statistics
(define-map user-article-stats
  { user: principal }
  {
    total-saved: uint,
    total-read: uint,
    total-never-read: uint,
    average-time-to-read: uint,
    guilt-coefficient: uint,
    last-activity: uint,
    current-queue-size: uint
  }
)

;; Store guilt metrics by time period
(define-map guilt-metrics
  { user: principal, period: uint }
  {
    guilt-score: uint,
    staleness-factor: uint,
    procrastination-index: uint,
    calculated-at: uint
  }
)

;; Track articles by staleness category
(define-map staleness-buckets
  { user: principal, bucket: (string-ascii 20) }
  {
    count: uint,
    oldest-timestamp: uint
  }
)

;; Store reading streaks
(define-map reading-streaks
  { user: principal }
  {
    current-streak: uint,
    longest-streak: uint,
    last-read-day: uint
  }
)

;; Private Functions

;; Calculate guilt coefficient based on saved vs read ratio
(define-private (calculate-guilt (total-saved uint) (total-read uint))
  (if (is-eq total-saved u0)
    u0
    (let
      (
        (read-percentage (/ (* total-read u100) total-saved))
        (guilt-score (- u100 read-percentage))
      )
      guilt-score
    )
  )
)

;; Calculate staleness factor based on age
(define-private (calculate-staleness (saved-at uint) (current-height uint))
  (let
    (
      (age (- current-height saved-at))
    )
    (if (> age u10000)
      u100
      (/ (* age u100) u10000)
    )
  )
)

;; Update global guilt index
(define-private (update-global-guilt (user-guilt uint))
  (let
    (
      (current-guilt (var-get global-guilt-index))
      (total-users (var-get total-saved-articles))
    )
    (if (is-eq total-users u0)
      (var-set global-guilt-index user-guilt)
      (var-set global-guilt-index (/ (+ current-guilt user-guilt) u2))
    )
    true
  )
)

;; Categorize article by staleness
(define-private (get-staleness-category (age uint))
  (if (<= age u1000)
    "fresh"
    (if (<= age u5000)
      "aging"
      (if (<= age u10000)
        "stale"
        "ancient"
      )
    )
  )
)

;; Public Functions

;; Save a new article to the read-later queue
(define-public (save-article (url-hash (buff 32)) (title (string-utf8 256)) (category (string-ascii 50)) (priority uint))
  (let
    (
      (user tx-sender)
      (current-stats (default-to
        { total-saved: u0, total-read: u0, total-never-read: u0, average-time-to-read: u0, guilt-coefficient: u0, last-activity: u0, current-queue-size: u0 }
        (map-get? user-article-stats { user: user })
      ))
      (new-article-id (+ (get total-saved current-stats) u1))
      (new-queue-size (+ (get current-queue-size current-stats) u1))
    )
    ;; Validate inputs
    (asserts! (<= priority u10) err-invalid-input)
    (asserts! (< (get current-queue-size current-stats) max-queue-size) err-queue-full)
    
    ;; Store article
    (map-set saved-articles
      { user: user, article-id: new-article-id }
      {
        url-hash: url-hash,
        title: title,
        saved-at: stacks-block-height,
        read-at: none,
        category: category,
        priority: priority,
        is-read: false
      }
    )
    
    ;; Update user stats
    (map-set user-article-stats
      { user: user }
      (merge current-stats {
        total-saved: new-article-id,
        last-activity: stacks-block-height,
        current-queue-size: new-queue-size
      })
    )
    
    ;; Update global counter
    (var-set total-saved-articles (+ (var-get total-saved-articles) u1))
    
    (ok new-article-id)
  )
)

;; Mark article as read
(define-public (mark-as-read (article-id uint))
  (let
    (
      (user tx-sender)
      (article (unwrap! (map-get? saved-articles { user: user, article-id: article-id }) err-not-found))
      (current-stats (unwrap! (map-get? user-article-stats { user: user }) err-not-found))
    )
    ;; Validate article isn't already read
    (asserts! (not (get is-read article)) err-invalid-input)
    
    (let
      (
        (time-to-read (- stacks-block-height (get saved-at article)))
        (new-total-read (+ (get total-read current-stats) u1))
        (new-average (/ (+ (* (get average-time-to-read current-stats) (get total-read current-stats)) time-to-read) new-total-read))
        (new-guilt (calculate-guilt (get total-saved current-stats) new-total-read))
      )
      ;; Update article
      (map-set saved-articles
        { user: user, article-id: article-id }
        (merge article { read-at: (some stacks-block-height), is-read: true })
      )
      
      ;; Update user stats
      (map-set user-article-stats
        { user: user }
        (merge current-stats {
          total-read: new-total-read,
          average-time-to-read: new-average,
          guilt-coefficient: new-guilt,
          last-activity: stacks-block-height,
          current-queue-size: (- (get current-queue-size current-stats) u1)
        })
      )
      
      ;; Update reading streak
      (update-reading-streak user)
      
      ;; Update global stats
      (var-set total-read-articles (+ (var-get total-read-articles) u1))
      (update-global-guilt new-guilt)
      
      (ok true)
    )
  )
)

;; Update reading streak
(define-private (update-reading-streak (user principal))
  (let
    (
      (streak-data (default-to
        { current-streak: u0, longest-streak: u0, last-read-day: u0 }
        (map-get? reading-streaks { user: user })
      ))
      (current-day (/ stacks-block-height u144)) ;; Approximate blocks per day
      (last-day (get last-read-day streak-data))
    )
    (if (is-eq (- current-day last-day) u1)
      ;; Consecutive day - increment streak
      (let
        (
          (new-streak (+ (get current-streak streak-data) u1))
        )
        (map-set reading-streaks
          { user: user }
          {
            current-streak: new-streak,
            longest-streak: (if (> new-streak (get longest-streak streak-data)) new-streak (get longest-streak streak-data)),
            last-read-day: current-day
          }
        )
      )
      ;; Non-consecutive - reset streak
      (map-set reading-streaks
        { user: user }
        {
          current-streak: u1,
          longest-streak: (get longest-streak streak-data),
          last-read-day: current-day
        }
      )
    )
  )
)

;; Calculate guilt metrics for a period
(define-public (calculate-guilt-metrics (period uint))
  (let
    (
      (user tx-sender)
      (stats (unwrap! (map-get? user-article-stats { user: user }) err-not-found))
    )
    (let
      (
        (guilt-score (get guilt-coefficient stats))
        (staleness (if (> (get current-queue-size stats) u0)
          (calculate-staleness (get last-activity stats) stacks-block-height)
          u0
        ))
        (procrastination (/ (* (get current-queue-size stats) u100) max-queue-size))
      )
      (map-set guilt-metrics
        { user: user, period: period }
        {
          guilt-score: guilt-score,
          staleness-factor: staleness,
          procrastination-index: procrastination,
          calculated-at: stacks-block-height
        }
      )
      (ok { guilt: guilt-score, staleness: staleness, procrastination: procrastination })
    )
  )
)

;; Read-only Functions

;; Get article details
(define-read-only (get-article (user principal) (article-id uint))
  (map-get? saved-articles { user: user, article-id: article-id })
)

;; Get user article statistics
(define-read-only (get-user-article-stats (user principal))
  (map-get? user-article-stats { user: user })
)

;; Get guilt metrics
(define-read-only (get-guilt-metrics (user principal) (period uint))
  (map-get? guilt-metrics { user: user, period: period })
)

;; Get reading streak
(define-read-only (get-reading-streak (user principal))
  (map-get? reading-streaks { user: user })
)

;; Get global statistics
(define-read-only (get-global-stats)
  (ok {
    total-saved: (var-get total-saved-articles),
    total-read: (var-get total-read-articles),
    guilt-index: (var-get global-guilt-index),
    never-read-percent: (var-get never-read-percentage)
  })
)

;; Check guilt level category
(define-read-only (get-guilt-category (user principal))
  (let
    (
      (stats (map-get? user-article-stats { user: user }))
    )
    (match stats
      user-data
        (let
          (
            (guilt (get guilt-coefficient user-data))
          )
          (ok (if (< guilt guilt-threshold-low)
            "clean-conscience"
            (if (< guilt guilt-threshold-medium)
              "mild-guilt"
              (if (< guilt guilt-threshold-high)
                "moderate-guilt"
                "crushing-guilt"
              )
            )
          ))
        )
      (err err-not-found)
    )
  )
)

;; title: read-it-later-to-never-read-transpiler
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

