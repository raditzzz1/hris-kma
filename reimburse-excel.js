// reimburse-excel.js — unduh daftar Request Payment ke Excel (3 lembar).
// Dimuat reimburse.html hanya saat tombol "Unduh Excel" ditekan.
// Memakai ExcelJS, bukan SheetJS seperti laporan.html, karena SheetJS versi
// gratis tidak bisa memberi warna, garis, dan judul kolom yang tetap terlihat.
async function muatPustakaExcel () {
  const pustaka = [
    ['ExcelJS', 'exceljs@4.4.0/dist/exceljs.min.js', 'sha384-Pqp51FUN2/qzfxZxBCtF0stpc9ONI6MYZpVqmo8m20SoaQCzf+arZvACkLkirlPz'],
    ['JSZip', 'jszip@3.10.1/dist/jszip.min.js', 'sha384-+mbV2IY1Zk/X1p/nWllGySJSUN8uMs+gUAN10Or95UBH0fpj6GfKgPmgC5EXieXG']
  ]
  await Promise.all(pustaka.filter(p => !window[p[0]]).map(p => new Promise((ok, gagal) => {
    const s = document.createElement('script')
    s.src = 'https://cdn.jsdelivr.net/npm/' + p[1]; s.integrity = p[2]; s.crossOrigin = 'anonymous'
    s.onload = ok; s.onerror = () => { s.remove(); gagal(new Error('Pustaka Excel gagal dimuat. Periksa internet, lalu coba lagi.')) }
    document.head.appendChild(s)
  })))
}

// daftar  : pengajuan yang sudah disaring, urut seperti di layar
// info    : { saringan, waktu, kategori, status, tanggal(ts) -> 'YYYY-MM-DD', semuaDihitung }
async function buatExcelReimburse (daftar, info) {
  const BIRU = 'FF004499', GARIS = { style: 'thin', color: { argb: 'FFD5DCE6' } }, KOTAK = { top: GARIS, left: GARIS, bottom: GARIS, right: GARIS }
  const WARNA = { menunggu: 'FF92400E', menunggu_bod: 'FF92400E', disetujui: 'FF1D4ED8', dibayar: 'FF166534', ditolak: 'FF991B1B', dibatalkan: 'FF475569' }
  const GUGUR = ['ditolak', 'dibatalkan']
  // Tanggal asli (bukan teks) supaya bisa diurutkan. ExcelJS memakai UTC.
  const tgl = iso => { if (!iso) return null; const [y, m, d] = iso.split('-').map(Number); return new Date(Date.UTC(y, m - 1, d)) }
  const wb = new ExcelJS.Workbook()
  wb.creator = 'HRIS PT Kawan Menengah Atas'; wb.created = new Date()

  // kolom: [judul, lebar, jenis]; jenis: teks | tengah | tanggal | uang | status | rekening
  function lembar (nama, judul, kolom, baris) {
    const AWAL = 5
    const ws = wb.addWorksheet(nama, {
      views: [{ state: 'frozen', xSplit: 2, ySplit: AWAL, showGridLines: false }],
      pageSetup: { paperSize: 9, orientation: 'landscape', fitToPage: true, fitToWidth: 1, fitToHeight: 0, printTitlesRow: `${AWAL}:${AWAL}`, margins: { left: .4, right: .4, top: .5, bottom: .5, header: .2, footer: .2 } },
      headerFooter: { oddFooter: '&L' + nama + '&RHalaman &P dari &N' }
    })
    ws.columns = kolom.map(k => ({ width: k[1] + 2 }))
    ws.getCell('A1').value = judul; ws.getCell('A1').font = { bold: true, size: 14, color: { argb: BIRU } }
    ws.getCell('A2').value = 'PT Kawan Menengah Atas. Diunduh ' + info.waktu
    ws.getCell('A3').value = 'Saringan: ' + info.saringan
    for (const a of ['A2', 'A3']) ws.getCell(a).font = { size: 10, color: { argb: 'FF64748B' } }
    ws.getRow(1).height = 22

    const kepala = ws.getRow(AWAL)
    kepala.values = kolom.map(k => k[2] === 'tanggal' ? k[0].replace(' ', '\n') : k[0]); kepala.height = 30
    kepala.eachCell((c, i) => {
      c.font = { bold: true, color: { argb: 'FFFFFFFF' } }; c.border = KOTAK   // jarak kanan kolom uang = tempat tanda panah
      c.fill = { type: 'pattern', pattern: 'solid', fgColor: { argb: BIRU } }
      c.alignment = { indent: { uang: 3, tengah: 0, tanggal: 0 }[kolom[i - 1][2]] ?? 1, vertical: 'middle', horizontal: kolom[i - 1][2] === 'uang' ? 'right' : ['tengah', 'tanggal'].includes(kolom[i - 1][2]) ? 'center' : 'left', wrapText: true }
    })
    baris.forEach((b, n) => {
      const r = ws.addRow(b.isi)
      r.eachCell({ includeEmpty: true }, (c, i) => {
        const jenis = kolom[i - 1][2]
        c.border = KOTAK
        c.alignment = { indent: ['tengah', 'tanggal'].includes(jenis) ? 0 : 1, vertical: 'top', horizontal: jenis === 'uang' ? 'right' : ['tengah', 'tanggal'].includes(jenis) ? 'center' : 'left', wrapText: jenis !== 'uang' && jenis !== 'tanggal' }
        if (n % 2) c.fill = { type: 'pattern', pattern: 'solid', fgColor: { argb: 'FFF5F8FC' } }
        if (jenis === 'uang') c.numFmt = '#,##0'
        if (jenis === 'tanggal') c.numFmt = 'dd/mm/yyyy'
        if (jenis === 'rekening') c.numFmt = '@'      // teks: angka nol di depan tidak hilang
        if (jenis === 'status') c.font = { bold: true, color: { argb: WARNA[b.status] || 'FF0F172A' } }
      })
    })
    const akhir = AWAL + baris.length, iU = kolom.findIndex(k => k[2] === 'uang') + 1, iS = kolom.findIndex(k => k[2] === 'status') + 1
    const hrf = i => ws.getColumn(i).letter, U = `${hrf(iU)}${AWAL + 1}:${hrf(iU)}${akhir}`, S = `${hrf(iS)}${AWAL + 1}:${hrf(iS)}${akhir}`
    // Aturannya sama dengan total di layar: yang ditolak/dibatalkan tidak dijumlahkan,
    // kecuali hanya itu yang tampil. SUBTOTAL(1xx) + OFFSET menilai baris satu per satu,
    // jadi totalnya ikut berubah saat disaring lewat tanda panah di Excel.
    const tampil = (kode, i) => `SUBTOTAL(${kode},OFFSET(${hrf(i)}${AWAL + 1},ROW(${S})-${AWAL + 1},0))`
    const sah = `(${S}<>"${info.status.ditolak}")*(${S}<>"${info.status.dibatalkan}")`
    const nSah = `SUMPRODUCT(${tampil(103, iS)},${sah})`
    const adaSah = baris.some(b => !GUGUR.includes(b.status))
    const hitung = baris.filter(b => info.semuaDihitung || !adaSah || !GUGUR.includes(b.status)).reduce((a, b) => a + b.isi[iU - 1], 0)
    // Baris kosong tipis: tanpa ini Excel menganggap TOTAL sebagai data dan
    // menyembunyikannya saat disaring.
    ws.getRow(akhir + 1).height = 4
    const total = ws.getRow(akhir + 2)
    for (let i = 1; i <= kolom.length; i++) {
      const c = total.getCell(i)
      c.border = { ...KOTAK, top: { style: 'medium', color: { argb: BIRU } } }; c.font = { bold: true }
      c.fill = { type: 'pattern', pattern: 'solid', fgColor: { argb: 'FFE3ECF8' } }; c.alignment = { vertical: 'middle', horizontal: 'left', indent: i === 1 ? 1 : 0 }
    }
    total.height = 22
    const TANPA = 'TOTAL (tanpa yang ditolak dan dibatalkan)'
    total.getCell(1).value = info.semuaDihitung ? 'TOTAL' : {
      formula: `IF(AND(${nSah}>0,SUBTOTAL(103,${S})>${nSah}),"${TANPA}","TOTAL")`,
      result: baris.some(b => GUGUR.includes(b.status)) && baris.some(b => !GUGUR.includes(b.status)) ? TANPA : 'TOTAL'
    }
    total.getCell(iU).value = {
      formula: info.semuaDihitung ? `SUBTOTAL(109,${U})` : `IF(${nSah}=0,SUBTOTAL(109,${U}),SUMPRODUCT(${tampil(109, iU)},${sah}))`, result: hitung
    }
    total.getCell(iU).numFmt = '#,##0'; total.getCell(iU).alignment = { vertical: 'middle', horizontal: 'right', indent: 1 }
    ws.autoFilter = { from: { row: AWAL, column: 1 }, to: { row: akhir, column: kolom.length } }
  }

  const kat = r => info.kategori[r.kategori] || r.kategori, sts = r => info.status[r.status] || r.status
  lembar('Pengajuan', 'Request Payment: daftar pengajuan', [
    ['Nomor', 16, 'teks'], ['Tanggal pengajuan', 13, 'tanggal'], ['Pemohon', 27, 'teks'], ['Divisi', 14, 'teks'], ['Kategori', 25, 'teks'], ['Keperluan', 42, 'teks'],
    ['Tanggal transaksi', 13, 'tanggal'], ['Total (Rp)', 16, 'uang'], ['Status', 25, 'status'], ['Tanggal dibayar', 13, 'tanggal'], ['Bukti', 30, 'teks']
  ], daftar.map(r => ({ status: r.status, isi: [
    r.nomor, tgl(info.tanggal(r.created_at)), r.nama_pemohon, r.divisi_pemohon || '', kat(r), r.keperluan,
    tgl(r.tanggal), Number(r.total), sts(r), r.dibayar_pada ? tgl(info.tanggal(r.dibayar_pada)) : null,
    r.bukti.length ? r.bukti.length + ' berkas' : 'Tanpa bukti: ' + (r.alasan_tanpa_bukti || '')
  ] })))
  lembar('Rincian Biaya', 'Request Payment: rincian biaya', [
    ['Nomor', 16, 'teks'], ['Tanggal pengajuan', 13, 'tanggal'], ['Pemohon', 27, 'teks'], ['Divisi', 14, 'teks'], ['Kategori', 25, 'teks'],
    ['Deskripsi', 50, 'teks'], ['Nominal (Rp)', 16, 'uang'], ['Status', 25, 'status']
  ], daftar.flatMap(r => r.rincian.map(x => ({ status: r.status, isi: [
    r.nomor, tgl(info.tanggal(r.created_at)), r.nama_pemohon, r.divisi_pemohon || '', kat(r), x.deskripsi, Number(x.nominal), sts(r)
  ] }))))
  lembar('Rekening Tujuan', 'Request Payment: rekening tujuan', [
    ['Nomor', 16, 'teks'], ['Pemohon', 27, 'teks'], ['Bank', 18, 'teks'], ['Nomor rekening', 24, 'rekening'], ['Nama pemilik', 32, 'teks'],
    ['Nominal transfer (Rp)', 25, 'uang'], ['Status', 25, 'status'], ['Tanggal dibayar', 13, 'tanggal']
  ], daftar.flatMap(r => r.rekening.map(x => ({ status: r.status, isi: [
    r.nomor, r.nama_pemohon, x.bank, x.no_rekening, x.nama_rekening, Number(x.nominal), sts(r), r.dibayar_pada ? tgl(info.tanggal(r.dibayar_pada)) : null
  ] }))))

  // Nomor rekening disimpan sebagai teks; ini mencegah segitiga hijau peringatan
  // Excel di tiap selnya. ExcelJS belum punya setelannya, jadi ditambahkan di sini.
  const zip = await JSZip.loadAsync(await wb.xlsx.writeBuffer()), f = 'xl/worksheets/sheet3.xml'
  const xml = await zip.file(f).async('string')
  zip.file(f, xml.replace('</worksheet>', '<ignoredErrors><ignoredError sqref="A1:H20000" numberStoredAsText="1"/></ignoredErrors></worksheet>'))
  return zip.generateAsync({ type: 'blob', compression: 'DEFLATE', mimeType: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' })
}
