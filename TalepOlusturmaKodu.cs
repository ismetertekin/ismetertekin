// Bu kod parçası, grup kodlarına göre farklı depolara talep oluşturma mantığını içerir

DataTable dtKritik = Malzeme.getKritik(5);

for (int i = 0; i < gvSiparisDurum.DataRowCount; i++)
{
    if (gvSiparisDurum.GetRowCellValue(i, "SEC").ToString() == "True" && !string.IsNullOrEmpty(gvSiparisDurum.GetRowCellValue(i, "TALEP_CARI_KODU").ToString()))
    {
        double miktar = Convert.ToDouble(gvSiparisDurum.GetRowCellValue(i, "SERBEST_MIKTAR")) > 0 ? Convert.ToDouble(gvSiparisDurum.GetRowCellValue(i, "SERBEST_MIKTAR")) : Convert.ToDouble(gvSiparisDurum.GetRowCellValue(i, "SIPARIS_VERILECEK_MIKTAR"));
        if (miktar > 0 || gvSiparisDurum.GetRowCellValue(i, "SECILEN_TARIHLER").ToString() != "")
        {
            if (Settings.Default.TalepGrupKodunaGoreFarkliDepolaraOlusturulsun && dtKritik.Rows.Count > 0)
            {
                DataTable dtGrup = Malzeme.getTuketimRaporUstMamulGruplari(gvSiparisDurum.GetRowCellValue(i, "STOK_KODU").ToString());
                if (dtGrup.Rows.Count > 0)
                {
                    double kalanMiktar = miktar;
                    
                    foreach (DataRow item in dtGrup.Rows)
                    {
                        string grupKodu = item["GRUP_KODU"].ToString();
                        double grupMiktari = Convert.ToDouble(item["MIKTAR"]);
                        
                        // dtKritik tablosunda bu grup kodunu ara
                        DataRow[] kritikSatirlar = dtKritik.Select("KOD = '" + grupKodu + "'");
                        
                        string depoKodu = "";
                        if (kritikSatirlar.Length > 0)
                        {
                            // Grup kodu kritik tabloda bulundu, GIRIS_DEPO'yu al
                            depoKodu = kritikSatirlar[0]["GIRIS_DEPO"].ToString();
                        }
                        else
                        {
                            // Grup kodu kritik tabloda yok, varsayılan depoyu kullan
                            depoKodu = Settings.Default.HammaddeDepoKodu;
                        }
                        
                        // Eğer kalan miktar varsa ve grup miktarı kadar talep oluştur
                        if (kalanMiktar > 0 && grupMiktari > 0)
                        {
                            double talepMiktari = Math.Min(grupMiktari, kalanMiktar);
                            
                            tmpTalepEkle(
                                gvSiparisDurum.GetRowCellValue(i, "STOK_KODU").ToString(),
                                gvSiparisDurum.GetRowCellValue(i, "YAPKOD").ToString(),
                                talepMiktari,
                                depoKodu,
                                gvSiparisDurum.GetRowCellValue(i, "TALEP_CARI_KODU").ToString(),
                                Convert.ToDateTime(gvSiparisDurum.GetRowCellValue(i, "TALEP_TARIHI")),
                                Convert.ToDouble(gvSiparisDurum.GetRowCellValue(i, "KDV")),
                                Convert.ToDouble(gvSiparisDurum.GetRowCellValue(i, "FIYAT")),
                                gvSiparisDurum.GetRowCellValue(i, "SECILEN_TARIHLER").ToString()
                            );
                            
                            kalanMiktar -= talepMiktari;
                        }
                    }
                    
                    // Eğer hala miktar kaldıysa, kalan miktarı varsayılan depo ile ekle
                    if (kalanMiktar > 0)
                    {
                        tmpTalepEkle(
                            gvSiparisDurum.GetRowCellValue(i, "STOK_KODU").ToString(),
                            gvSiparisDurum.GetRowCellValue(i, "YAPKOD").ToString(),
                            kalanMiktar,
                            Settings.Default.HammaddeDepoKodu,
                            gvSiparisDurum.GetRowCellValue(i, "TALEP_CARI_KODU").ToString(),
                            Convert.ToDateTime(gvSiparisDurum.GetRowCellValue(i, "TALEP_TARIHI")),
                            Convert.ToDouble(gvSiparisDurum.GetRowCellValue(i, "KDV")),
                            Convert.ToDouble(gvSiparisDurum.GetRowCellValue(i, "FIYAT")),
                            gvSiparisDurum.GetRowCellValue(i, "SECILEN_TARIHLER").ToString()
                        );
                    }
                }
                else
                {
                    // dtGrup boşsa, normal şekilde ekle
                    tmpTalepEkle(
                        gvSiparisDurum.GetRowCellValue(i, "STOK_KODU").ToString(),
                        gvSiparisDurum.GetRowCellValue(i, "YAPKOD").ToString(),
                        miktar,
                        Settings.Default.HammaddeDepoKodu,
                        gvSiparisDurum.GetRowCellValue(i, "TALEP_CARI_KODU").ToString(),
                        Convert.ToDateTime(gvSiparisDurum.GetRowCellValue(i, "TALEP_TARIHI")),
                        Convert.ToDouble(gvSiparisDurum.GetRowCellValue(i, "KDV")),
                        Convert.ToDouble(gvSiparisDurum.GetRowCellValue(i, "FIYAT")),
                        gvSiparisDurum.GetRowCellValue(i, "SECILEN_TARIHLER").ToString()
                    );
                }
            }
            else
            {
                tmpTalepEkle(
                    gvSiparisDurum.GetRowCellValue(i, "STOK_KODU").ToString(),
                    gvSiparisDurum.GetRowCellValue(i, "YAPKOD").ToString(),
                    miktar,
                    gvSiparisDurum.GetRowCellValue(i, "DEPO_KODU").ToString(),
                    gvSiparisDurum.GetRowCellValue(i, "TALEP_CARI_KODU").ToString(),
                    Convert.ToDateTime(gvSiparisDurum.GetRowCellValue(i, "TALEP_TARIHI")),
                    Convert.ToDouble(gvSiparisDurum.GetRowCellValue(i, "KDV")),
                    Convert.ToDouble(gvSiparisDurum.GetRowCellValue(i, "FIYAT")),
                    gvSiparisDurum.GetRowCellValue(i, "SECILEN_TARIHLER").ToString()
                );
            }
        }
    }
}
