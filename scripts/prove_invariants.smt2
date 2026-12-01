; z3 scripts/prove_invariants.smt2
; Each query asks for a counterexample. Expected output: five unsat results.
(set-logic QF_LIA)

; GhostManager+Window.swift, clampToVisibleScreens: both axes use the same
; formula once a screen is selected. One tick = 1/2 point. Restrict inputs
; to practical coordinates where every modeled CGFloat operation is exact.
(define-fun minI ((a Int) (b Int)) Int (ite (< a b) a b))
(define-fun maxI ((a Int) (b Int)) Int (ite (> a b) a b))
(declare-const screenMin Int)
(declare-const screenSize Int)
(declare-const width Int)
(declare-const position Int)
(define-fun screenMax () Int (+ screenMin screenSize))
(define-fun clamp ((x Int)) Int (maxI screenMin (minI x (- screenMax width))))
(push)
(assert (and (<= (- 1073741824) screenMin 1073741824)
             (<= (- 1073741824) position 1073741824)
             (<= 0 screenSize 1073741824) (<= 0 width 1073741824)))
(assert (not (and
    (=> (<= width screenSize)
        (and (<= screenMin (clamp position)) (<= (+ (clamp position) width) screenMax)))
    (=> (> width screenSize) (= (clamp position) screenMin))
    (=> (and (<= screenMin position) (<= (+ position width) screenMax))
        (= (clamp position) position))
    (= (clamp (clamp position)) (clamp position)))))
(check-sat)
(pop)

; FmoSharedMemory.swift, write(_:mutex:): 4-byte length + payload + NUL.
; The mapping must have its requested size. Header and terminator must fit
; even for empty and truncated payloads; UInt32 must represent the length.
(declare-const capacity Int)
(declare-const inputCount Int)
(define-fun written () Int (minI inputCount (- capacity 5)))
(define-fun terminator () Int (+ 4 written))
(push)
(assert (and (<= 5 capacity 4294967300) (<= 0 inputCount 9223372036854775807)))
(assert (not (and
    (<= 0 written 4294967295)
    (<= written inputCount)
    (< terminator capacity)
    (=> (<= inputCount (- capacity 5)) (= written inputCount))
    (=> (> inputCount (- capacity 5)) (= terminator (- capacity 1))))))
(check-sat)
(pop)

; GhostManager.swift, BalloonViewModel.transformedBoundary(_:deletion:).
; Remapping a removed text interval preserves boundary order and the
; ordering of each boundary relative to any surviving UTF-16 code unit.
(declare-const oldLength Int)
(declare-const deletionStart Int)
(declare-const deletionEnd Int)
(declare-const firstBoundary Int)
(declare-const secondBoundary Int)
(declare-const survivor Int)
(define-fun removedLength () Int (- deletionEnd deletionStart))
(define-fun remap ((offset Int)) Int
    (ite (<= offset deletionStart) offset
        (ite (>= offset deletionEnd) (- offset removedLength) deletionStart)))
(push)
(assert (and (<= 0 deletionStart) (< deletionStart deletionEnd) (<= deletionEnd oldLength)
             (<= 0 firstBoundary secondBoundary oldLength)
             (<= 0 survivor) (< survivor oldLength)
             (or (< survivor deletionStart) (>= survivor deletionEnd))))
(assert (not (and
    (<= 0 (remap firstBoundary) (remap secondBoundary) (- oldLength removedLength))
    (= (<= firstBoundary survivor) (<= (remap firstBoundary) (remap survivor))))))
(check-sat)
(pop)

; GhostManager.swift, discardPlayback and processNextUnit(generation:).
; An old callback cannot consume a new script's queue before a full UInt64 wrap.
(define-fun generationModulus () Int 18446744073709551616)
(declare-const callbackGeneration Int)
(declare-const playbackReplacements Int)
(define-fun currentGeneration () Int
    (mod (+ callbackGeneration playbackReplacements) generationModulus))
(push)
(assert (and (<= 0 callbackGeneration) (< callbackGeneration generationModulus)
             (<= 0 playbackReplacements) (< playbackReplacements generationModulus)))
(assert (not (= (= callbackGeneration currentGeneration) (= playbackReplacements 0))))
(check-sat)
(pop)

; BalloonView.validTextRect: normalized coordinates lie within the image.
; ScriptTextDialog converts the vertical origin to the AppKit bottom edge.
; One unit is one pixel, before any uniform downscaling to fit the display.
(declare-const imageExtent Int)
(declare-const nearOffset Int)
(declare-const farOffset Int)
(define-fun relative ((offset Int)) Int (ite (< offset 0) (+ imageExtent offset) offset))
(define-fun nearEdge () Int (minI imageExtent (maxI 0 (relative nearOffset))))
(define-fun farInput () Int (ite (= farOffset 0) imageExtent (relative farOffset)))
(define-fun farEdge () Int (minI imageExtent (maxI nearEdge farInput)))
(define-fun flippedOrigin () Int (- imageExtent farEdge))
(define-fun intervalSize () Int (- farEdge nearEdge))
(push)
(assert (and (<= 0 imageExtent 1073741824)
             (<= (- 1073741824) nearOffset 1073741824)
             (<= (- 1073741824) farOffset 1073741824)))
(assert (not (and
    (<= 0 nearEdge farEdge imageExtent)
    (<= 0 intervalSize imageExtent)
    (<= 0 flippedOrigin (+ flippedOrigin intervalSize) imageExtent)
    (= (+ flippedOrigin intervalSize) (- imageExtent nearEdge))
    (=> (= farOffset 0) (= farEdge imageExtent)))))
(check-sat)
(pop)
