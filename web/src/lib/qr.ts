// QR-Code lokal erzeugen (Einladungslink «Fahrzeug teilen»): Kodierung mit der kleinen, gepinnten Bibliothek `uqr`
// (MIT, ohne Abhängigkeiten), Darstellung als ein SVG-Pfad (inline, kein data:-Bild, keine externe Ressource).
// Wird nur im lazy geladenen Teilen-Dialog importiert (nicht im Startpfad).
import { encode } from 'uqr'

export interface QrSvg {
  /** Kantenlänge in Modulen inkl. Ruhezone */
  size: number
  /** SVG-Pfad der dunklen Module (Zeilenläufe als Rechtecke) */
  path: string
}

/** Pfad aus der Modulmatrix: zusammenhängende dunkle Module je Zeile als ein Rechteck. */
export function qrPath(data: readonly (readonly boolean[])[]): string {
  const parts: string[] = []
  data.forEach((row, y) => {
    for (let x = 0; x < row.length; x++) {
      if (!row[x]) continue
      let len = 1
      while (row[x + len]) len++
      parts.push(`M${x} ${y}h${len}v1h-${len}z`)
      x += len - 1
    }
  })
  return parts.join('')
}

/** QR-Code für einen Text (Fehlerkorrektur M, Ruhezone 4 Module wie von ISO/IEC 18004 verlangt). */
export function qrSvg(text: string): QrSvg {
  const qr = encode(text, { ecc: 'M', border: 4 })
  return { size: qr.size, path: qrPath(qr.data) }
}
