/-
Theorems about the obligations submitted by roc-star. No assumption that an
arbitrary Roc function respects its symbolic encoding is implicit here.
-/
import Std

namespace RocStar
variable {S E A B C : Type}

/-- Reachability includes the initial states and every finite legal trace. -/
inductive Reach (init : S → Prop) (edge : S → S → Prop) : S → Prop
  | start {s} : init s → Reach init edge s
  | next {s t} : Reach init edge s → edge s t → Reach init edge t

theorem induction_closed {init domain safe : S → Prop} {edge : S → S → Prop}
    (base : ∀ s, init s → domain s ∧ safe s)
    (step : ∀ s t, domain s → safe s → edge s t → domain t ∧ safe t)
    {s} (r : Reach init edge s) : domain s ∧ safe s := by
  induction r with
  | start h => exact base _ h
  | next _ h ih => exact step _ _ ih.1 ih.2 h

/-- A partial successor must return a defined, representable state. Merely
checking rules quantified over successful steps can lose the failing case. -/
def ActionOK (domain safe : S → Prop) (legal : S → E → Prop)
    (run : S → E → Option S) (rule : S → E → S → Prop) : Prop :=
  ∀ s e, domain s → safe s → legal s e →
    ∃ t, run s e = some t ∧ domain t ∧ safe t ∧ rule s e t

def Edge (legal : S → E → Prop) (run : S → E → Option S) (s t : S) : Prop :=
  ∃ e, legal s e ∧ run s e = some t

theorem enabled_steps_defined {init domain safe : S → Prop} {legal : S → E → Prop}
    {run : S → E → Option S} {rule : S → E → S → Prop}
    (base : ∀ s, init s → domain s ∧ safe s)
    (checked : ActionOK domain safe legal run rule)
    {s e} (r : Reach init (Edge legal run) s) (h : legal s e) :
    ∃ t, run s e = some t ∧ domain t ∧ safe t ∧ rule s e t := by
  have step : ∀ a b, domain a → safe a → Edge legal run a b → domain b ∧ safe b := by
    rintro a b da pa ⟨ev, enabled, result⟩
    obtain ⟨t, ht, dt, pt, _⟩ := checked a ev da pa enabled
    have eq : t = b := Option.some.inj (ht.symm.trans result)
    exact eq ▸ And.intro dt pt
  have inv := induction_closed base step r
  exact checked s e inv.1 inv.2 h

/-- k-induction for a finite trace. P can include domain, definedness,
and the rule on the preceding transition. No assumption of infinite progress. -/
theorem k_induction {n k : Nat} {P : Nat → Prop}
    (base : ∀ i, i < k → i ≤ n → P i)
    (step : ∀ i, k ≤ i → i ≤ n → (∀ j, i - k ≤ j → j < i → P j) → P i) :
    ∀ i, i ≤ n → P i := by
  intro i
  induction i using Nat.strongRecOn with
  | ind i ih =>
    intro bound
    by_cases early : i < k
    · exact base i early bound
    · have enough : k ≤ i := by omega
      exact step i enough bound (fun j _ prior => ih j prior (by omega))

/-- If compression accepts only pairwise different states, any shortest
bad path satisfies that filter when equality reflects state identity. -/
theorem shortest_has_no_repeat {edge : S → S → Prop} {bad : S → Prop}
    (n : Nat) (s : Nat → S) (same : S → S → Prop)
    (faithful : ∀ a b, same a b → a = b)
    (path : ∀ i, i < n → edge (s i) (s (i+1)))
    (last : bad (s n))
    (minimal : ∀ m, m < n → ∀ t : Nat → S, t 0 = s 0 →
      (∀ i, i < m → edge (t i) (t (i+1))) → ¬ bad (t m))
    (i j : Nat) (ij : i < j) (jn : j ≤ n) : ¬ same (s i) (s j) := by
  intro eq
  have join := faithful _ _ eq
  let t := fun k => if k ≤ i then s k else s (k + (j-i))
  have splice : ∀ k, i ≤ k → t k = s (k + (j-i)) := by
    intro k hk
    by_cases h : k ≤ i
    · have ki : k = i := by omega
      subst k
      have a : i + (j-i) = j := by omega
      simp [t, a, join]
    · simp [t, h]
  apply minimal (n - (j-i)) (by omega) t (by simp [t])
  · intro k hk
    by_cases h : k < i
    · simpa [t, Nat.le_of_lt h, show k + 1 ≤ i by omega] using path k (by omega)
    · rw [splice k (by omega), splice (k+1) (by omega),
          show k + 1 + (j-i) = k + (j-i) + 1 by omega]
      exact path _ (by omega)
  · rw [splice _ (by omega), show n - (j-i) + (j-i) = n by omega]
    exact last

/-- Guard and change suffice only for a witness drawn from the event domain.
A genuine rest must trigger the checked resting-state predicate. -/
theorem rest_sound {events moves : E → Prop} {allowed : Prop} (w : E)
    (legal : events w) (checked : ¬ moves w → allowed)
    (rest : ∀ e, events e → ¬ moves e) : allowed :=
  checked (rest w legal)

/-- A proved frontier must imply membership in the next quantifier domain. -/
theorem transfer {src : A → Prop} {domain frontier goal : B → Prop} {f : A → B}
    (image : ∀ a, src a → domain (f a))
    (stage : ∀ a, src a → frontier (f a))
    (next : ∀ b, domain b → frontier b → goal b) :
    ∀ a, src a → goal (f a) :=
  fun a ha => next _ (image a ha) (stage a ha)

/-- Retaining the source and substituting the map also works for non-surjective maps. -/
theorem transfer_substitute {src : A → Prop} {frontier : B → Prop} {goal : C → Prop}
    {f : A → B} {g : B → C}
    (stage : ∀ a, src a → frontier (f a))
    (next : ∀ a, src a → frontier (f a) → goal (g (f a))) :
    ∀ a, src a → goal (g (f a)) :=
  fun a ha => next a ha (stage a ha)

theorem bridge_total {src : A → Prop} {domain post : B → Prop} {link : A → B → Prop}
    (feasible : ∀ a, src a → ∃ b, domain b ∧ link a b)
    (checked : ∀ a b, src a → domain b → link a b → post b) :
    ∀ a, src a → ∃ b, domain b ∧ link a b ∧ post b := by
  intro a ha
  obtain ⟨b, hb, related⟩ := feasible a ha
  exact ⟨b, hb, related, checked a b ha hb related⟩

/-- Concrete refinement requires coverage of every reachable concrete edge. -/
theorem simulation {init : A → Prop} {modelInit : B → Prop}
    {edge : A → A → Prop} {modelEdge : B → B → Prop}
    (lift : A → B) (base : ∀ a, init a → modelInit (lift a))
    (covers : ∀ a b, Reach init edge a → edge a b → modelEdge (lift a) (lift b))
    {a} (r : Reach init edge a) : Reach modelInit modelEdge (lift a) := by
  induction r with
  | start h => exact .start (base _ h)
  | next prev h ih => exact .next ih (covers _ _ prev h)

/-- Checked CNF unsatisfiability transfers only with a complete encoding
of every failure, including exceptions. -/
theorem certified {domain : A → Prop} {claim : A → Option Bool} {cnf : B → Prop}
    (complete : ∀ a, domain a → claim a ≠ some true → ∃ b, cnf b)
    (unsat : ∀ b, ¬ cnf b) : ∀ a, domain a → claim a = some true := by
  intro a ha
  apply Classical.byContradiction
  intro h
  obtain ⟨b, hb⟩ := complete a ha h
  exact unsat b hb

/-- At the signed boundary the truncating quotient lies outside [-m,m),
but the truncating remainder lies inside. -/
theorem signed_min (m : Int) (positive : 0 < m) :
    (-m).tdiv (-1) = m ∧ (-m).tmod (-1) = 0 ∧
    ¬ ((-m).tdiv (-1) < m) ∧ -m ≤ (-m).tmod (-1) ∧ (-m).tmod (-1) < m := by
  simp [Int.tdiv_neg, Int.tmod_neg, Int.tdiv_one, Int.tmod_one, Int.neg_neg, positive]
  omega

/-- One witness per action suffices, even if the proposed value is illegal:
the membership guard must short-circuit before it can show progress. -/
theorem guarded_rest {legal moves : A → E → Prop} {allowed : Prop} (w : A → E)
    (checked : (∀ a, legal a (w a) → ¬ moves a (w a)) → allowed)
    (rest : ∀ a e, legal a e → ¬ moves a e) : allowed :=
  checked (fun a => rest a (w a))

section Cores
variable {test : A → S → Option Bool} {goal : S → Prop}

/-- Ordered implication for a single assignment. A crash fails the
obligation, a false guard passes it, and true continues into the tail. -/
def Pass (test : A → S → Option Bool) (goal : S → Prop) (s : S) : List A → Prop
  | [] => goal s
  | a :: rest => match test a s with
    | none => False
    | some false => True
    | some true => Pass test goal s rest

def Valid (test : A → S → Option Bool) (goal : S → Prop) (xs : List A) :=
  ∀ s, Pass test goal s xs

/-- If two suffixes disagree behind the same prefix, each earlier test
must have passed. Removing earlier tests preserves the disagreement. -/
private theorem earlier {xs ys u v : List A} {s : S} (sub : ys.Sublist xs)
    (yes : Pass test goal s (xs ++ u)) (no : ¬ Pass test goal s (xs ++ v)) :
    ¬ Pass test goal s (ys ++ v) := by
  induction sub
  · exact no
  all_goals
    rename_i x _ ih
    cases h : test x s with
    | none => simp [Pass, h] at yes
    | some b =>
      cases b with
      | false => simp [Pass, h] at no
      | true =>
        simp [Pass, h] at yes no ⊢
        exact ih yes no

/-- Successful reverse deletion runs. The suffix is already fixed.
Aborted or unknown queries do not produce a derivation. -/
inductive Deletion (test : A → S → Option Bool) (goal : S → Prop) :
    List A → List A → List A → Prop where
  | done {tail} : Deletion test goal [] tail []
  | drop {xs a tail kept} : Valid test goal (xs ++ tail) →
      Deletion test goal xs tail kept → Deletion test goal (xs ++ [a]) tail kept
  | keep {xs a tail kept} : (∃ s, ¬ Pass test goal s (xs ++ tail)) →
      Deletion test goal xs (a :: tail) kept →
      Deletion test goal (xs ++ [a]) tail (kept ++ [a])

theorem ordered_minimal {xs tail kept : List A}
    (run : Deletion test goal xs tail kept) (start : Valid test goal (xs ++ tail)) :
    kept.Sublist xs ∧ Valid test goal (kept ++ tail) ∧
    ∀ ys, ys.Sublist kept → Valid test goal (ys ++ tail) → ys = kept := by
  induction run with
  | done =>
    refine ⟨.slnil, start, ?_⟩
    intro ys sub _
    cases sub
    rfl
  | @drop xs a tail kept valid _ ih =>
    obtain ⟨sub, ok, minimal⟩ := ih valid
    exact ⟨sub.trans (List.sublist_append_left _ _), ok, minimal⟩
  | @keep xs a tail kept witness _ ih =>
    simp only [List.append_assoc, List.singleton_append] at start ⊢
    obtain ⟨sub, ok, minimal⟩ := ih start
    refine ⟨sub.append_right _, ok, ?_⟩
    intro ys cut valid
    obtain ⟨us, vs, rfl, small, last⟩ := List.sublist_append_iff.mp cut
    cases last
    · rename_i h
      cases h
      obtain ⟨s, bad⟩ := witness
      exact False.elim (earlier (small.trans sub) (start s) bad (by simpa using valid s))
    · rename_i h
      cases h
      have eq := minimal us small (by simpa using valid)
      rw [eq]

end Cores

/-- A total bridge is checked by quantifying over both sets of raw inputs.
Instantiate the target input at the proposed witness, even when decoding
the target is many-to-one. -/
theorem raw_bridge {src : A → Prop} {valid : B → Prop} {link : A → C → Prop}
    {post : C → Prop} (decode : B → C) (w : A → B)
    (bounds : ∀ a, src a → valid (w a))
    (coverage : ∀ a b, src a → valid b → b = w a → link a (decode b))
    (checked : ∀ a b, src a → valid b → link a (decode b) → post (decode b)) :
    ∀ a, src a → ∃ b, valid b ∧ link a (decode b) ∧ post (decode b) :=
  bridge_total (link := fun a b => link a (decode b))
    (fun a ha => ⟨w a, bounds a ha, coverage a _ ha (bounds a ha) rfl⟩) checked

/-- An exhausted finite search establishes safety when every successor
has a stored representative and every observed key hit preserves identity.
No claim is made about a depth frontier left open. -/
theorem exhausted {init seen safe : S → Prop} {edge : S → S → Prop} (key : S → A)
    (start : ∀ s, init s → seen s)
    (closed : ∀ s t, seen s → edge s t → ∃ u, seen u ∧ key u = key t)
    (hits : ∀ s t u, seen s → edge s t → seen u → key u = key t → u = t)
    (checked : ∀ s, seen s → safe s) {t} (r : Reach init edge t) : safe t := by
  apply checked
  induction r with
  | start h => exact start _ h
  | @next s t _ e ih =>
    obtain ⟨u, su, eq⟩ := closed s t ih e
    exact hits s t u ih e su eq ▸ su

/-- A commuting diamond lets an adjacent pair swap before any common
suffix. This local fact assumes the two events remain enabled in either
order. It makes no assertion about intermediate labels or fairness. -/
def runTrace (step : S → E → Option S) (s : S) : List E → Option S
  | [] => some s
  | e :: rest => (step s e).bind fun t => runTrace step t rest

theorem swap_pair (step : S → E → Option S) {s left right : S} {a b : E}
    (first : step s a = some left) (second : step s b = some right)
    (preserved : ∃ t, step left b = some t)
    (commute : step left b = step right a) (suffix : List E) :
    ∃ t, step right a = some t ∧
      runTrace step s (a :: b :: suffix) = runTrace step t suffix ∧
      runTrace step s (b :: a :: suffix) = runTrace step t suffix := by
  obtain ⟨t, h⟩ := preserved
  have other := commute.symm.trans h
  exact ⟨t, other, by simp [runTrace, first, h], by simp [runTrace, second, other]⟩

end RocStar
