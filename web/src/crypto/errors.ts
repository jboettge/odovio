/**
 * Einziger Fehlertyp der Krypto-Suite odovio-v1 (docs/KRYPTO-SPEC.md, Kap. 7): jede fehlgeschlagene Prüfung (Tag,
 * Signatur, Prüfsumme, Länge, Kodierung) ist ein harter Fehler ohne Teilergebnis. Meldungen sind feste deutsche Texte
 * und nennen nie Schlüssel- oder Klartext-Inhalte; Fehler der Bibliotheken werden bewusst nicht als `cause` angehängt.
 */
export class CryptoError extends Error {
  override readonly name = 'CryptoError'
}
