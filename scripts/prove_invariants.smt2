; z3 scripts/prove_invariants.smt2
; Each query asks for a counterexample. Expected output: unsat, unsat.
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
(assert (and (<= 5 capacity 4294967300) (<= 0 inputCount 9223372036854775807)))
(assert (not (and
    (<= 0 written 4294967295)
    (<= written inputCount)
    (< terminator capacity)
    (=> (<= inputCount (- capacity 5)) (= written inputCount))
    (=> (> inputCount (- capacity 5)) (= terminator (- capacity 1))))))
(check-sat)
