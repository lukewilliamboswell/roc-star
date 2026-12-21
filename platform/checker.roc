# Internal pure verification modules as a zero-dependency package. No
# application can import it: a platform dependency resolves to main.roc. It is
# test-only and does not belong in the released bundle.
package [Blast, Circuit, CnfCompile, LratCheck, RupCheck, Term] {}
