/*
===================================================================================
    MSSQL Index Bakım Procedure'ü
    
    Açıklama: Tüm tablolardaki indexlerin fragmentasyon durumunu kontrol eder
              ve duruma göre REORGANIZE veya REBUILD işlemi uygular.
    
    Fragmentasyon Kuralları:
    - %5'in altı      : İşlem yapılmaz
    - %5 - %30 arası  : REORGANIZE (online, daha az kaynak kullanır)
    - %30 ve üstü     : REBUILD (daha etkili ama daha fazla kaynak kullanır)
    
    Kullanım: EXEC dbo.sp_IndexMaintenance
              EXEC dbo.sp_IndexMaintenance @DatabaseName = 'MyDatabase'
              EXEC dbo.sp_IndexMaintenance @MinPageCount = 500, @ReorgThreshold = 10
===================================================================================
*/

CREATE OR ALTER PROCEDURE dbo.sp_IndexMaintenance
    @DatabaseName NVARCHAR(128) = NULL,          -- NULL ise mevcut veritabanı kullanılır
    @MinPageCount INT = 1000,                     -- Minimum sayfa sayısı (küçük indexleri atla)
    @ReorgThreshold FLOAT = 5.0,                  -- Reorganize eşiği (%)
    @RebuildThreshold FLOAT = 30.0,               -- Rebuild eşiği (%)
    @OnlineRebuild BIT = 1,                       -- Online rebuild kullan (Enterprise Edition)
    @MaxDOP INT = NULL,                           -- Maksimum paralel işlem sayısı
    @SortInTempDB BIT = 1,                        -- TempDB'de sıralama yap
    @FillFactor INT = NULL,                       -- Fill factor (NULL ise mevcut değer korunur)
    @LOBCompaction BIT = 1,                       -- LOB verilerini sıkıştır
    @ExecuteCommands BIT = 1,                     -- 0 ise sadece komutları gösterir
    @PrintProgress BIT = 1,                       -- İlerleme mesajları yazdır
    @LogToTable BIT = 0,                          -- Sonuçları tabloya kaydet
    @ExcludeSchemas NVARCHAR(MAX) = NULL,         -- Hariç tutulacak şemalar (virgülle ayrılmış)
    @ExcludeTables NVARCHAR(MAX) = NULL           -- Hariç tutulacak tablolar (virgülle ayrılmış)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    -- Değişkenler
    DECLARE @SQL NVARCHAR(MAX);
    DECLARE @SchemaName NVARCHAR(128);
    DECLARE @TableName NVARCHAR(128);
    DECLARE @IndexName NVARCHAR(128);
    DECLARE @IndexType NVARCHAR(60);
    DECLARE @Fragmentation FLOAT;
    DECLARE @PageCount BIGINT;
    DECLARE @PartitionNumber INT;
    DECLARE @Operation NVARCHAR(20);
    DECLARE @StartTime DATETIME;
    DECLARE @EndTime DATETIME;
    DECLARE @ErrorMessage NVARCHAR(4000);
    DECLARE @RowCount INT;
    DECLARE @CurrentRow INT = 0;
    DECLARE @TotalProcessed INT = 0;
    DECLARE @TotalReorganized INT = 0;
    DECLARE @TotalRebuilt INT = 0;
    DECLARE @TotalSkipped INT = 0;
    DECLARE @TotalErrors INT = 0;
    DECLARE @EditionCheck INT;
    DECLARE @DbName NVARCHAR(128);

    -- Veritabanı adını belirle
    SET @DbName = ISNULL(@DatabaseName, DB_NAME());

    -- Veritabanı var mı kontrol et
    IF DB_ID(@DbName) IS NULL
    BEGIN
        RAISERROR('Veritabanı bulunamadı: %s', 16, 1, @DbName);
        RETURN -1;
    END

    -- Enterprise Edition kontrolü (Online Rebuild için)
    SET @EditionCheck = CASE 
        WHEN SERVERPROPERTY('EngineEdition') = 3 THEN 1  -- Enterprise
        WHEN SERVERPROPERTY('EngineEdition') = 8 THEN 1  -- Managed Instance
        ELSE 0 
    END;

    IF @OnlineRebuild = 1 AND @EditionCheck = 0
    BEGIN
        IF @PrintProgress = 1
            PRINT 'UYARI: Online rebuild sadece Enterprise Edition''da desteklenir. Offline rebuild kullanılacak.';
        SET @OnlineRebuild = 0;
    END

    -- Log tablosu oluştur (eğer istenmişse)
    IF @LogToTable = 1
    BEGIN
        IF NOT EXISTS (SELECT 1 FROM sys.tables WHERE name = 'IndexMaintenanceLog' AND schema_id = SCHEMA_ID('dbo'))
        BEGIN
            CREATE TABLE dbo.IndexMaintenanceLog (
                LogID INT IDENTITY(1,1) PRIMARY KEY,
                ExecutionDate DATETIME DEFAULT GETDATE(),
                DatabaseName NVARCHAR(128),
                SchemaName NVARCHAR(128),
                TableName NVARCHAR(128),
                IndexName NVARCHAR(128),
                IndexType NVARCHAR(60),
                PartitionNumber INT,
                FragmentationBefore FLOAT,
                PageCount BIGINT,
                Operation NVARCHAR(20),
                DurationSeconds INT,
                Status NVARCHAR(20),
                ErrorMessage NVARCHAR(4000)
            );
        END
    END

    -- Geçici tablo: İşlenecek indexler
    CREATE TABLE #IndexesToProcess (
        RowID INT IDENTITY(1,1) PRIMARY KEY,
        SchemaName NVARCHAR(128),
        TableName NVARCHAR(128),
        IndexName NVARCHAR(128),
        IndexType NVARCHAR(60),
        PartitionNumber INT,
        Fragmentation FLOAT,
        PageCount BIGINT,
        Operation NVARCHAR(20),
        Processed BIT DEFAULT 0
    );

    -- Hariç tutulacak şemaları geçici tabloya al
    CREATE TABLE #ExcludeSchemas (SchemaName NVARCHAR(128));
    IF @ExcludeSchemas IS NOT NULL
    BEGIN
        INSERT INTO #ExcludeSchemas (SchemaName)
        SELECT LTRIM(RTRIM(value)) 
        FROM STRING_SPLIT(@ExcludeSchemas, ',');
    END

    -- Hariç tutulacak tabloları geçici tabloya al
    CREATE TABLE #ExcludeTables (TableName NVARCHAR(128));
    IF @ExcludeTables IS NOT NULL
    BEGIN
        INSERT INTO #ExcludeTables (TableName)
        SELECT LTRIM(RTRIM(value)) 
        FROM STRING_SPLIT(@ExcludeTables, ',');
    END

    -- Fragmentasyon bilgilerini topla
    IF @PrintProgress = 1
        PRINT 'Index fragmentasyon bilgileri toplanıyor...';

    SET @SQL = N'
    USE ' + QUOTENAME(@DbName) + N';
    
    INSERT INTO #IndexesToProcess (SchemaName, TableName, IndexName, IndexType, PartitionNumber, Fragmentation, PageCount, Operation)
    SELECT 
        s.name AS SchemaName,
        t.name AS TableName,
        i.name AS IndexName,
        i.type_desc AS IndexType,
        ps.partition_number AS PartitionNumber,
        ps.avg_fragmentation_in_percent AS Fragmentation,
        ps.page_count AS PageCount,
        CASE 
            WHEN ps.avg_fragmentation_in_percent >= @RebuildThreshold THEN ''REBUILD''
            WHEN ps.avg_fragmentation_in_percent >= @ReorgThreshold THEN ''REORGANIZE''
            ELSE ''SKIP''
        END AS Operation
    FROM sys.dm_db_index_physical_stats(DB_ID(), NULL, NULL, NULL, ''LIMITED'') ps
    INNER JOIN sys.indexes i ON ps.object_id = i.object_id AND ps.index_id = i.index_id
    INNER JOIN sys.tables t ON i.object_id = t.object_id
    INNER JOIN sys.schemas s ON t.schema_id = s.schema_id
    WHERE 
        i.name IS NOT NULL                                    -- Heap olmayan
        AND ps.page_count >= @MinPageCount                    -- Minimum sayfa sayısı
        AND ps.avg_fragmentation_in_percent >= @ReorgThreshold -- Minimum fragmentasyon
        AND ps.index_id > 0                                   -- Heap değil
        AND t.is_ms_shipped = 0                               -- Sistem tablosu değil
        AND s.name NOT IN (SELECT SchemaName FROM #ExcludeSchemas)
        AND t.name NOT IN (SELECT TableName FROM #ExcludeTables)
    ORDER BY 
        ps.avg_fragmentation_in_percent DESC,                 -- En fragmentli önce
        ps.page_count DESC;                                   -- Büyük indexler önce
    ';

    EXEC sp_executesql @SQL, 
        N'@MinPageCount INT, @ReorgThreshold FLOAT, @RebuildThreshold FLOAT',
        @MinPageCount, @ReorgThreshold, @RebuildThreshold;

    -- Toplam işlenecek index sayısı
    SELECT @RowCount = COUNT(*) FROM #IndexesToProcess WHERE Operation != 'SKIP';

    IF @PrintProgress = 1
    BEGIN
        PRINT '----------------------------------------';
        PRINT 'Veritabanı: ' + @DbName;
        PRINT 'İşlenecek toplam index sayısı: ' + CAST(@RowCount AS VARCHAR(10));
        PRINT 'Reorganize eşiği: ' + CAST(@ReorgThreshold AS VARCHAR(10)) + '%';
        PRINT 'Rebuild eşiği: ' + CAST(@RebuildThreshold AS VARCHAR(10)) + '%';
        PRINT 'Minimum sayfa sayısı: ' + CAST(@MinPageCount AS VARCHAR(10));
        PRINT 'Online Rebuild: ' + CASE WHEN @OnlineRebuild = 1 THEN 'Evet' ELSE 'Hayır' END;
        PRINT '----------------------------------------';
    END

    -- Eğer işlenecek index yoksa çık
    IF @RowCount = 0
    BEGIN
        IF @PrintProgress = 1
            PRINT 'İşlenecek fragmentli index bulunamadı.';
        
        DROP TABLE #IndexesToProcess;
        DROP TABLE #ExcludeSchemas;
        DROP TABLE #ExcludeTables;
        RETURN 0;
    END

    -- Her indexi işle
    DECLARE index_cursor CURSOR LOCAL FAST_FORWARD FOR
        SELECT 
            RowID,
            SchemaName,
            TableName,
            IndexName,
            IndexType,
            PartitionNumber,
            Fragmentation,
            PageCount,
            Operation
        FROM #IndexesToProcess
        WHERE Operation != 'SKIP'
        ORDER BY RowID;

    OPEN index_cursor;
    FETCH NEXT FROM index_cursor INTO 
        @CurrentRow, @SchemaName, @TableName, @IndexName, @IndexType,
        @PartitionNumber, @Fragmentation, @PageCount, @Operation;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @StartTime = GETDATE();
        SET @ErrorMessage = NULL;
        SET @TotalProcessed = @TotalProcessed + 1;

        -- İlerleme mesajı
        IF @PrintProgress = 1
        BEGIN
            PRINT '';
            PRINT '[' + CAST(@TotalProcessed AS VARCHAR(10)) + '/' + CAST(@RowCount AS VARCHAR(10)) + '] ' +
                  @Operation + ': ' + QUOTENAME(@SchemaName) + '.' + QUOTENAME(@TableName) + '.' + QUOTENAME(@IndexName);
            PRINT '    Fragmentasyon: ' + CAST(ROUND(@Fragmentation, 2) AS VARCHAR(10)) + '% | ' +
                  'Sayfa: ' + CAST(@PageCount AS VARCHAR(20)) + ' | ' +
                  'Tip: ' + @IndexType + ' | ' +
                  'Partition: ' + CAST(@PartitionNumber AS VARCHAR(10));
        END

        -- SQL komutunu oluştur
        IF @Operation = 'REORGANIZE'
        BEGIN
            SET @SQL = N'USE ' + QUOTENAME(@DbName) + N'; ' +
                       N'ALTER INDEX ' + QUOTENAME(@IndexName) + 
                       N' ON ' + QUOTENAME(@SchemaName) + N'.' + QUOTENAME(@TableName) + 
                       N' REORGANIZE';
            
            -- Partition belirt
            IF @PartitionNumber > 1
                SET @SQL = @SQL + N' PARTITION = ' + CAST(@PartitionNumber AS NVARCHAR(10));
            
            -- LOB Compaction
            IF @LOBCompaction = 1
                SET @SQL = @SQL + N' WITH (LOB_COMPACTION = ON)';
            ELSE
                SET @SQL = @SQL + N' WITH (LOB_COMPACTION = OFF)';
        END
        ELSE IF @Operation = 'REBUILD'
        BEGIN
            SET @SQL = N'USE ' + QUOTENAME(@DbName) + N'; ' +
                       N'ALTER INDEX ' + QUOTENAME(@IndexName) + 
                       N' ON ' + QUOTENAME(@SchemaName) + N'.' + QUOTENAME(@TableName) + 
                       N' REBUILD';
            
            -- Partition belirt
            IF @PartitionNumber > 1
                SET @SQL = @SQL + N' PARTITION = ' + CAST(@PartitionNumber AS NVARCHAR(10));
            
            -- WITH seçenekleri
            DECLARE @WithOptions NVARCHAR(MAX) = N'';
            
            -- Online rebuild
            IF @OnlineRebuild = 1
                SET @WithOptions = @WithOptions + N'ONLINE = ON, ';
            ELSE
                SET @WithOptions = @WithOptions + N'ONLINE = OFF, ';
            
            -- Sort in TempDB
            IF @SortInTempDB = 1
                SET @WithOptions = @WithOptions + N'SORT_IN_TEMPDB = ON, ';
            
            -- MaxDOP
            IF @MaxDOP IS NOT NULL
                SET @WithOptions = @WithOptions + N'MAXDOP = ' + CAST(@MaxDOP AS NVARCHAR(10)) + N', ';
            
            -- Fill Factor
            IF @FillFactor IS NOT NULL
                SET @WithOptions = @WithOptions + N'FILLFACTOR = ' + CAST(@FillFactor AS NVARCHAR(10)) + N', ';
            
            -- WITH kısmını ekle
            IF LEN(@WithOptions) > 0
            BEGIN
                SET @WithOptions = LEFT(@WithOptions, LEN(@WithOptions) - 1); -- Son virgülü kaldır
                SET @SQL = @SQL + N' WITH (' + @WithOptions + N')';
            END
        END

        -- Komutu göster veya çalıştır
        IF @ExecuteCommands = 0
        BEGIN
            PRINT '    SQL: ' + @SQL;
        END
        ELSE
        BEGIN
            BEGIN TRY
                EXEC sp_executesql @SQL;
                SET @EndTime = GETDATE();
                
                IF @Operation = 'REORGANIZE'
                    SET @TotalReorganized = @TotalReorganized + 1;
                ELSE
                    SET @TotalRebuilt = @TotalRebuilt + 1;
                
                IF @PrintProgress = 1
                    PRINT '    ✓ Başarılı (' + CAST(DATEDIFF(SECOND, @StartTime, @EndTime) AS VARCHAR(10)) + ' saniye)';
                
                -- Log tablosuna kaydet
                IF @LogToTable = 1
                BEGIN
                    INSERT INTO dbo.IndexMaintenanceLog (
                        DatabaseName, SchemaName, TableName, IndexName, IndexType,
                        PartitionNumber, FragmentationBefore, PageCount, Operation,
                        DurationSeconds, Status, ErrorMessage
                    )
                    VALUES (
                        @DbName, @SchemaName, @TableName, @IndexName, @IndexType,
                        @PartitionNumber, @Fragmentation, @PageCount, @Operation,
                        DATEDIFF(SECOND, @StartTime, @EndTime), 'SUCCESS', NULL
                    );
                END
            END TRY
            BEGIN CATCH
                SET @ErrorMessage = ERROR_MESSAGE();
                SET @TotalErrors = @TotalErrors + 1;
                SET @EndTime = GETDATE();
                
                IF @PrintProgress = 1
                    PRINT '    ✗ HATA: ' + @ErrorMessage;
                
                -- Log tablosuna kaydet
                IF @LogToTable = 1
                BEGIN
                    INSERT INTO dbo.IndexMaintenanceLog (
                        DatabaseName, SchemaName, TableName, IndexName, IndexType,
                        PartitionNumber, FragmentationBefore, PageCount, Operation,
                        DurationSeconds, Status, ErrorMessage
                    )
                    VALUES (
                        @DbName, @SchemaName, @TableName, @IndexName, @IndexType,
                        @PartitionNumber, @Fragmentation, @PageCount, @Operation,
                        DATEDIFF(SECOND, @StartTime, @EndTime), 'ERROR', @ErrorMessage
                    );
                END
            END CATCH
        END

        -- Sonraki index
        FETCH NEXT FROM index_cursor INTO 
            @CurrentRow, @SchemaName, @TableName, @IndexName, @IndexType,
            @PartitionNumber, @Fragmentation, @PageCount, @Operation;
    END

    CLOSE index_cursor;
    DEALLOCATE index_cursor;

    -- Özet rapor
    IF @PrintProgress = 1
    BEGIN
        PRINT '';
        PRINT '========================================';
        PRINT 'INDEX BAKIM ÖZET RAPORU';
        PRINT '========================================';
        PRINT 'Veritabanı: ' + @DbName;
        PRINT 'Toplam işlenen: ' + CAST(@TotalProcessed AS VARCHAR(10));
        PRINT 'Reorganize edilen: ' + CAST(@TotalReorganized AS VARCHAR(10));
        PRINT 'Rebuild edilen: ' + CAST(@TotalRebuilt AS VARCHAR(10));
        PRINT 'Hata sayısı: ' + CAST(@TotalErrors AS VARCHAR(10));
        PRINT '========================================';
    END

    -- Sonuç tablosunu göster
    SELECT 
        SchemaName AS [Şema],
        TableName AS [Tablo],
        IndexName AS [Index],
        IndexType AS [Tip],
        PartitionNumber AS [Partition],
        CAST(ROUND(Fragmentation, 2) AS DECIMAL(5,2)) AS [Fragmentasyon %],
        PageCount AS [Sayfa Sayısı],
        Operation AS [İşlem]
    FROM #IndexesToProcess
    ORDER BY Fragmentation DESC;

    -- Temizlik
    DROP TABLE #IndexesToProcess;
    DROP TABLE #ExcludeSchemas;
    DROP TABLE #ExcludeTables;

    RETURN 0;
END
GO

/*
===================================================================================
    KULLANIM ÖRNEKLERİ
===================================================================================

-- 1. Varsayılan ayarlarla çalıştır (mevcut veritabanı)
EXEC dbo.sp_IndexMaintenance;

-- 2. Belirli bir veritabanı için çalıştır
EXEC dbo.sp_IndexMaintenance @DatabaseName = 'AdventureWorks';

-- 3. Sadece komutları göster, çalıştırma (test modu)
EXEC dbo.sp_IndexMaintenance @ExecuteCommands = 0;

-- 4. Özel eşiklerle çalıştır
EXEC dbo.sp_IndexMaintenance 
    @ReorgThreshold = 10.0,      -- %10'dan fazla fragmentasyon için reorganize
    @RebuildThreshold = 25.0;    -- %25'den fazla fragmentasyon için rebuild

-- 5. Minimum sayfa sayısını değiştir (küçük tabloları atla)
EXEC dbo.sp_IndexMaintenance @MinPageCount = 500;

-- 6. Log tablosuna kaydet
EXEC dbo.sp_IndexMaintenance @LogToTable = 1;

-- 7. Belirli şemaları hariç tut
EXEC dbo.sp_IndexMaintenance @ExcludeSchemas = 'sys,staging,temp';

-- 8. Belirli tabloları hariç tut
EXEC dbo.sp_IndexMaintenance @ExcludeTables = 'LogTable,AuditTrail,TempData';

-- 9. Offline rebuild (Enterprise olmayan sürümler için)
EXEC dbo.sp_IndexMaintenance @OnlineRebuild = 0;

-- 10. Tüm seçeneklerle
EXEC dbo.sp_IndexMaintenance 
    @DatabaseName = 'MyDatabase',
    @MinPageCount = 500,
    @ReorgThreshold = 5.0,
    @RebuildThreshold = 30.0,
    @OnlineRebuild = 1,
    @MaxDOP = 4,
    @SortInTempDB = 1,
    @FillFactor = 80,
    @LOBCompaction = 1,
    @ExecuteCommands = 1,
    @PrintProgress = 1,
    @LogToTable = 1,
    @ExcludeSchemas = 'staging',
    @ExcludeTables = 'LogTable';

-- Log tablosunu görüntüle
SELECT * FROM dbo.IndexMaintenanceLog ORDER BY ExecutionDate DESC;

===================================================================================
*/
