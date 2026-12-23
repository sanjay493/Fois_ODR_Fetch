Attribute VB_Name = "Module1"
Option Explicit

' Setup lists on the Report sheet (row 1 = header, entries from row 2 down):
'   CL:CM  wagon types in report order | counts towards Pending Allotment (Y/N)
'          "<type> GP" = GP (GPWIS) indents of that type. New types are appended automatically.
'   CO:CP  destination columns in report order | SAIL plant (Y/N). New ones appended automatically
'          (flag N). A destination gets a column only when it has indents.
'   CR     loading stations: which indents are imported, and the rows of Rake_Position.
Private Const SETUP_SHEET As String = "Report"
Private Const TYPE_LIST As String = "Report!$CL$2:$CL$60"
Private Const OTHERS_DEST As String = "SALES"
Private Const REPORT_SHEET As String = "Rake_Position"
Private Const CELL_TOTAL As String = "Total: "

' Used only when Report!CR is empty.
Private Const DEFAULT_STATIONS As String = "BYFS,ISCG,SOBK,FOS,SSMK,PBSB,HLSR,IISM"

' Pieces of the ODR column AA formula.
Private Const WAGON_CLASS As String = "IFERROR(VLOOKUP($Q2,Report!$CI$2:$CJ$200,2,FALSE),$Q2)"
Private Const GP_FLAG As String = "IFERROR(VLOOKUP($Z2,Indent_Hist!$N$2:$O$5000,2,FALSE),"""")"

Private mStep As String
Private mOriginalPrinter As String

Sub copy_both()
    Dim wsRake As Worksheet
    Dim saveLocation As String

    On Error GoTo Failed

    mStep = "fetching the reports from FOIS"
    If Not FetchFromFois() Then Exit Sub

    Application.ScreenUpdating = False
    mStep = "copy_odr": copy_odr
    mStep = "copy_gpwis": copy_gpwis
    mStep = "copy_Allotments": copy_Allotments

    mStep = "closing the CSV files and Backup_Data.xlsx"
    CloseIfOpen "foistest.csv", False
    CloseIfOpen "foistest0.csv", False
    CloseIfOpen "allottest2.csv", False
    CloseIfOpen "Backup_Data.xlsx", True

    Application.Calculate

    mStep = "building the Rake_Position report"
    Dim report As Range
    UsePdfPrinter
    Set report = BuildRakePosition()
    Set wsRake = report.Worksheet

    mStep = "exporting the Rake_Position PDF"
    saveLocation = ThisWorkbook.Path & "\Indent-" & Format(Now, "dd-mm") & ".pdf"
    wsRake.ExportAsFixedFormat Type:=xlTypePDF, Filename:=saveLocation
    RestorePrinter

    Application.ScreenUpdating = True
    ThisWorkbook.Activate
    wsRake.Activate
    report.Select
    report.Copy
    Exit Sub

Failed:
    RestorePrinter
    Application.ScreenUpdating = True
    Application.DisplayAlerts = True
    Application.CutCopyMode = False
    MsgBox "copy_both stopped while " & mStep & ":" & vbCrLf & vbCrLf & _
           "Error " & Err.Number & ": " & Err.Description, vbExclamation, "copy_both"
End Sub


Sub copy_odr()
    Dim src As Worksheet, ws As Worksheet, bak As Worksheet
    Dim lastRow As Long, n As Long

    Set src = OpenCsv("foistest.csv")
    Set bak = OpenBackup().Worksheets("ODR_Backup")

    ' ODR_Fetch.py writes the portal's two header rows; drop them so they don't become data.
    DropLeadingTextRows src
    src.Rows(1).Insert Shift:=xlDown, CopyOrigin:=xlFormatFromLeftOrAbove
    src.Range("A1:W1").Value = Array("S.no", "Div", "From", "Dem_No", "Date", "Time", _
        "Loading_Date", "CNSR", "CNSG", "CMDT", "TT", "PC", "PBF", "VIA", "R_CMDT", "DSTN", _
        "W_type", "Units", "8W", "O_Units", "O_8W", "S_Units", "S_Time")

    lastRow = LastRowIn(src, "H")
    DeleteBlankRows src.Range("H2:H" & lastRow)
    lastRow = LastRowIn(src, "H")
    ' One row per indent; the rows it drops get 0 outstanding units, so the >25 filter below skips them.
    KeepMainLines src, lastRow

    ' Clear last run's rows. AB2:AC2 hold the formulas that are filled down, so keep them.
    Set ws = ThisWorkbook.Worksheets("ODR")
    ShowAllRows ws
    n = ClearToRow(ws)
    ws.Range("A2:AA" & n).ClearContents
    ws.Range("AB3:AC" & n).ClearContents

    src.Range("A1:X" & lastRow).AutoFilter Field:=3, Criteria1:=LoadingStations(), _
        Operator:=xlFilterValues
    src.Range("A1:X" & lastRow).AutoFilter Field:=20, Criteria1:=">25"
    If Not CopyVisibleRows(src.Range("A1:X" & lastRow), ws.Range("A2"), xlPasteValues) Then
        MsgBox "No ODR rows matched the station filter; the ODR sheet is left empty.", _
            vbInformation, "copy_both"
        ThisWorkbook.Save
        Exit Sub
    End If

    n = LastRowIn(ws, "A")
    ws.Range("X2:X" & n).Value = Now
    ws.Range("X2:X" & n).NumberFormat = ws.Range("X2").NumberFormat
    ' Destinations not listed in Report!CI:CJ are grouped as SALES.
    ws.Range("Y2").Formula = "=IFERROR(VLOOKUP(P2,Report!$CI$2:$CJ$200,2,FALSE),""SALES"")"
    ws.Range("AF2").Copy
    ws.Range("Z2").PasteSpecial Paste:=xlPasteFormulas
    Application.CutCopyMode = False
    ' Wagon type from Report!CI:CJ (an unlisted wagon type shows its own code). A GP indent
    ' becomes "<type> GP" when Report!CL lists that name. An indent missing from Indent_Hist is not GP.
    ws.Range("AA2").Formula = "=IF(AND(" & GP_FLAG & "=""GP"",COUNTIF(" & TYPE_LIST & "," & _
        WAGON_CLASS & "&"" GP"")>0)," & WAGON_CLASS & "&"" GP""," & WAGON_CLASS & ")"
    If n > 2 Then ws.Range("Y2:AC2").AutoFill Destination:=ws.Range("Y2:AC" & n)
    Application.Calculate

    ThisWorkbook.Save

    AppendValues ws.Range("A2:AA" & n), bak
End Sub


' FOIS lists a mixed rake on several lines, one per wagon type. Keeps the line with the most
' outstanding units for each indent (columns B:P) and zeroes the outstanding units (T) of the
' others. An indent whose rake has come is zeroed completely, even if the rake is up to 25 wagons short
' of its indented units (R): FOIS can go on showing all of them outstanding after the supply (V).
Private Sub KeepMainLines(ByVal ws As Worksheet, ByVal lastRow As Long)
    Dim data As Variant, outUnits As Variant, key As String, lineKey As String
    Dim best As Object, seen As Object, indented As Object, supplied As Object
    Dim keys() As String, i As Long, c As Long
    If lastRow < 2 Then Exit Sub

    Set best = CreateObject("Scripting.Dictionary")
    Set seen = CreateObject("Scripting.Dictionary")
    Set indented = CreateObject("Scripting.Dictionary")
    Set supplied = CreateObject("Scripting.Dictionary")
    data = ws.Range("A2:W" & lastRow).Value2
    ReDim keys(1 To UBound(data, 1))

    For i = 1 To UBound(data, 1)
        key = ""
        For c = 2 To 16: key = key & "|" & CStr(data(i, c)): Next
        keys(i) = key
        ' An exact repeat of a line must not count its units twice.
        lineKey = key & "|" & CStr(data(i, 17)) & "|" & CStr(data(i, 18)) & "|" & CStr(data(i, 20))
        If Not seen.Exists(lineKey) Then
            seen.Add lineKey, True
            indented(key) = indented(key) + Val(CStr(data(i, 18)))
        End If
        If Val(CStr(data(i, 22))) > supplied(key) Then supplied(key) = Val(CStr(data(i, 22)))
        If Not best.Exists(key) Then
            best.Add key, i
        ElseIf Val(CStr(data(i, 20))) > Val(CStr(data(best(key), 20))) Then
            best(key) = i
        End If
    Next

    ReDim outUnits(1 To UBound(data, 1), 1 To 1)
    For i = 1 To UBound(data, 1)
        key = keys(i)
        outUnits(i, 1) = data(i, 20)
        If best(key) <> i Then outUnits(i, 1) = 0
        If supplied(key) > 0 And indented(key) - supplied(key) <= 25 Then outUnits(i, 1) = 0
    Next
    ws.Range("T2:T" & lastRow).Value2 = outUnits
End Sub

Sub copy_gpwis()
    Dim src As Worksheet, ws As Worksheet
    Dim lastRow As Long, n As Long

    Set src = OpenCsv("foistest0.csv")

    src.Rows(1).Insert Shift:=xlDown, CopyOrigin:=xlFormatFromLeftOrAbove
    src.Range("A1:L1").Value = Array("CLUSTER", "STATION FROM", "PRIORITY", "SUB PRIORITY", _
        "SCHEME CODE", "PREMIUM FLAG", "EXPECTED LOADING TIME", "DEMAND TIME", _
        "DEMAND NUMBER", "CONSIGNOR", "CONSIGNEE", "STATION TO")

    lastRow = LastRowIn(src, "A")
    DeleteBlankRows src.Range("A2:A" & lastRow)
    lastRow = LastRowIn(src, "A")
    src.Range("A1:M" & lastRow).RemoveDuplicates Columns:=Array(1, 2, 3, 4, 5, 6, 7, 8, 9, _
        10, 11, 12), Header:=xlYes
    lastRow = LastRowIn(src, "A")

    Set ws = ThisWorkbook.Worksheets("Indent_Hist")
    ShowAllRows ws
    n = ClearToRow(ws)
    ws.Range("A2:M" & n).ClearContents
    ' N2:O2 hold the indent key and GP flag formulas that are filled down, so keep them.
    ws.Range("N3:O" & n).ClearContents

    src.Range("A1:L" & lastRow).AutoFilter Field:=2, Criteria1:=LoadingStations(), _
        Operator:=xlFilterValues
    If Not CopyVisibleRows(src.Range("A1:L" & lastRow), ws.Range("A2")) Then Exit Sub

    n = LastRowIn(ws, "B")
    ws.Range("M2:M" & n).Value = Now
    ws.Range("M2:M" & n).NumberFormat = ws.Range("M2").NumberFormat
    If n > 2 Then ws.Range("N2:O2").AutoFill Destination:=ws.Range("N2:O" & n)

    AppendValues ws.Range("A2:M" & n), OpenBackup().Worksheets("GPWIS_Backup")
End Sub


Sub copy_Allotments()
    Dim src As Worksheet, ws As Worksheet
    Dim lastRow As Long, n As Long

    Set src = OpenCsv("allottest2.csv")

    src.Rows(1).Insert Shift:=xlDown, CopyOrigin:=xlFormatFromLeftOrAbove
    src.Range("A1:Q1").Value = Array("S.no", "Date", "Cluster", "Loading_Station", _
        "Customer_Code", "Customer_Name", "Station_To", "Indent_No", "Indent_Date", _
        "Priority", "Sub_Priority", "Scheme_Code", "Premium_Flag", "Exp_Loading_Time", _
        "Permit_Number", "Permit_Date", "Permit_Validity")

    lastRow = LastRowIn(src, "B")
    DeleteBlankRows src.Range("B2:B" & lastRow)
    lastRow = LastRowIn(src, "B")
    src.Range("A1:Q" & lastRow).RemoveDuplicates Columns:=Array(2, 3, 4, 5, 6, 7, 8, 9, 10, _
        11, 12, 13, 14, 15, 16, 17), Header:=xlYes
    lastRow = LastRowIn(src, "D")

    ' R2:S2 hold the lookup key formula and label that are filled down, so keep them.
    Set ws = ThisWorkbook.Worksheets("ALLOW")
    ShowAllRows ws
    n = ClearToRow(ws)
    ws.Range("A2:Q" & n).ClearContents
    ws.Range("R3:S" & n).ClearContents

    src.Range("A1:Q" & lastRow).AutoFilter Field:=4, Criteria1:=LoadingStations(), _
        Operator:=xlFilterValues
    If Not CopyVisibleRows(src.Range("A1:Q" & lastRow), ws.Range("A2")) Then Exit Sub

    n = LastRowIn(ws, "C")
    If n > 2 Then ws.Range("R2:S2").AutoFill Destination:=ws.Range("R2:S" & n)
End Sub


' ---------- Rake_Position: the destination-wise report, rebuilt from ODR on every run ----------

' Builds the report and returns its range (for the PDF and the clipboard copy).
Function BuildRakePosition() As Range
    Dim types As Object, typeFlag As Object, dests As Object, sailFlag As Object, stations As Object
    Dim indents As Object, pending As Object
    Dim data As Variant, i As Long, n As Long
    Dim st As String, dst As String, typ As String, remarks As String, k As Variant

    Set types = ReadList("CL", typeFlag)
    Set dests = ReadList("CO", sailFlag)
    Set stations = CreateObject("Scripting.Dictionary")
    For Each k In ToStrings(LoadingStations())
        If Not stations.Exists(k) Then stations.Add k, True
    Next

    Set indents = CreateObject("Scripting.Dictionary")
    Set pending = CreateObject("Scripting.Dictionary")

    ShowAllRows ThisWorkbook.Worksheets("ODR")
    With ThisWorkbook.Worksheets("ODR")
        n = LastRowIn(ThisWorkbook.Worksheets("ODR"), "A")
        If n >= 2 Then data = .Range("A2:AC" & n).Value
    End With

    If n >= 2 Then
        For i = 1 To UBound(data, 1)
            st = CellText(data(i, 3)): dst = CellText(data(i, 25))
            typ = CellText(data(i, 27)): remarks = CellText(data(i, 29))
            If stations.Exists(st) And Len(dst) > 0 And Len(typ) > 0 Then
                ' New codes join the setup lists, so they show up now and can be reordered later.
                If Not types.Exists(typ) Then AppendToList "CL", typ, "Y", types, typeFlag
                If Not dests.Exists(dst) Then AppendToList "CO", dst, "N", dests, sailFlag
                Bump indents, st & "|" & dst & "|" & typ
                Bump indents, st & "|" & dst
                If remarks <> "Allotment Done" And typeFlag(typ) = "Y" Then
                    Bump pending, st & "|" & dst & "|" & typ
                    Bump pending, st & "|" & dst
                End If
            End If
        Next i
    End If

    ' Column order: the CO list, with SALES (everything not listed in CI:CJ) last.
    ' Only destinations with at least one indent get a column.
    Dim cols As Collection: Set cols = New Collection
    For Each k In dests.Keys
        If k <> OTHERS_DEST And SumCount(indents, "", CStr(k), stations) > 0 Then cols.Add k
    Next
    If SumCount(indents, "", OTHERS_DEST, stations) > 0 Or cols.Count = 0 Then cols.Add OTHERS_DEST

    Dim ws As Worksheet: Set ws = ReportSheet()
    Dim r As Long, c As Long, lastCol As Long, totalCol As Long, firstRow As Long
    ws.Cells.Clear
    totalCol = 4 + cols.Count
    lastCol = totalCol

    ws.Range("B1").Value = "Indent & Allotment Position Destination Wise as on " & _
        Format(Now, "dd-mm-yyyy hh:mm") & " Hrs"
    ws.Range(ws.Cells(1, 2), ws.Cells(1, lastCol)).Merge
    ws.Cells(2, 2).Value = "Station"
    For c = 1 To cols.Count
        ws.Cells(2, 3 + c).Value = cols(c)
    Next c
    ws.Cells(2, totalCol).Value = "Total"

    ' One "Indents" and one "Pending Allotment" row per station, then the totals.
    r = 3: firstRow = 3
    Dim stKey As Variant, stList As Collection: Set stList = New Collection
    For Each stKey In stations.Keys: stList.Add CStr(stKey): Next
    stList.Add "Total"

    Dim s As Long, cnt As Long, pcnt As Long
    For s = 1 To stList.Count
        st = stList(s)
        ws.Cells(r, 2).Value = st
        ws.Range(ws.Cells(r, 2), ws.Cells(r + 1, 2)).Merge
        ws.Cells(r, 3).Value = "Indents"
        ws.Cells(r + 1, 3).Value = "Pending Allotment"
        cnt = 0: pcnt = 0
        For c = 1 To cols.Count
            dst = cols(c)
            ws.Cells(r, 3 + c).Value = MixText(indents, IIf(st = "Total", "", st), dst, types, stations)
            ws.Cells(r + 1, 3 + c).Value = MixText(pending, IIf(st = "Total", "", st), dst, types, stations)
            cnt = cnt + SumCount(indents, IIf(st = "Total", "", st), dst, stations)
            pcnt = pcnt + SumCount(pending, IIf(st = "Total", "", st), dst, stations)
        Next c
        ws.Cells(r, totalCol).Value = cnt
        ws.Cells(r + 1, totalCol).Value = pcnt
        r = r + 2
    Next s
    Dim tableEnd As Long: tableEnd = r - 1

    ' SAIL / Others summary (SAIL = destinations flagged Y in Report!CP).
    Dim sailI As Long, sailP As Long, othI As Long, othP As Long
    For c = 1 To cols.Count
        dst = cols(c)
        If sailFlag.Exists(dst) And sailFlag(dst) = "Y" Then
            sailI = sailI + SumCount(indents, "", dst, stations)
            sailP = sailP + SumCount(pending, "", dst, stations)
        Else
            othI = othI + SumCount(indents, "", dst, stations)
            othP = othP + SumCount(pending, "", dst, stations)
        End If
    Next c
    r = r + 1
    Dim sumTop As Long: sumTop = r
    ws.Cells(r, 4).Resize(1, 3).Value = Array("SAIL", "Others", "Total")
    ws.Cells(r + 1, 2).Value = "Indents"
    ws.Cells(r + 1, 4).Resize(1, 3).Value = Array(sailI, othI, sailI + othI)
    ws.Cells(r + 2, 2).Value = "Allotment Available"
    ws.Cells(r + 2, 4).Resize(1, 3).Value = Array(sailI - sailP, othI - othP, sailI + othI - sailP - othP)
    ws.Cells(r + 3, 2).Value = "Allotment Pending"
    ws.Cells(r + 3, 4).Resize(1, 3).Value = Array(sailP, othP, sailP + othP)
    Dim m As Long
    For m = r To r + 3: ws.Range(ws.Cells(m, 2), ws.Cells(m, 3)).Merge: Next m
    r = r + 5

    ' Legend from Report!CI:CJ, so renamed or added codes are explained automatically.
    ws.Cells(r, 2).Value = WagonLegend(types)
    ws.Range(ws.Cells(r, 2), ws.Cells(r, lastCol)).Merge
    ws.Cells(r + 1, 2).Value = "Note: '<type> GP' = SAIL GPWIS indents of that type. Blank cells under " & _
        """Pending Allotment"" mean no allotment is pending against the placed indents."
    ws.Range(ws.Cells(r + 1, 2), ws.Cells(r + 1, lastCol)).Merge
    Dim lastRow As Long: lastRow = r + 1

    FormatRakePosition ws, lastCol, totalCol, tableEnd, sumTop, lastRow
    Set BuildRakePosition = ws.Range(ws.Cells(1, 2), ws.Cells(lastRow, lastCol))
    On Error Resume Next
    ws.PageSetup.PrintArea = BuildRakePosition.Address
    On Error GoTo 0
End Function

Private Sub FormatRakePosition(ByVal ws As Worksheet, ByVal lastCol As Long, ByVal totalCol As Long, _
        ByVal tableEnd As Long, ByVal sumTop As Long, ByVal lastRow As Long)
    Dim tbl As Range, r As Long
    ws.Cells.Font.Name = "Calibri": ws.Cells.Font.Size = 10
    With ws.Range("B1")
        .Font.Bold = True: .Font.Size = 13: .HorizontalAlignment = xlCenter
    End With
    Set tbl = ws.Range(ws.Cells(2, 2), ws.Cells(tableEnd, lastCol))
    With tbl
        .Borders.LineStyle = xlContinuous
        .HorizontalAlignment = xlCenter: .VerticalAlignment = xlCenter: .WrapText = True
    End With
    With ws.Range(ws.Cells(2, 2), ws.Cells(2, lastCol))
        .Font.Bold = True: .Interior.Color = RGB(221, 235, 247)
    End With
    ws.Range(ws.Cells(3, 2), ws.Cells(tableEnd, 2)).Font.Bold = True
    ws.Range(ws.Cells(3, totalCol), ws.Cells(tableEnd, totalCol)).Font.Bold = True
    For r = 4 To tableEnd Step 2
        ws.Range(ws.Cells(r, 3), ws.Cells(r, lastCol)).Interior.Color = RGB(255, 242, 204)
    Next r
    With ws.Range(ws.Cells(tableEnd - 1, 2), ws.Cells(tableEnd, lastCol))
        .Font.Bold = True: .Borders(xlEdgeTop).Weight = xlMedium
    End With
    With ws.Range(ws.Cells(sumTop, 2), ws.Cells(sumTop + 3, 6))
        .Borders.LineStyle = xlContinuous: .HorizontalAlignment = xlCenter
    End With
    ws.Range(ws.Cells(sumTop, 2), ws.Cells(sumTop, 6)).Font.Bold = True
    ws.Range(ws.Cells(sumTop, 2), ws.Cells(sumTop + 3, 2)).Font.Bold = True
    ws.Range(ws.Cells(lastRow - 1, 2), ws.Cells(lastRow, lastCol)).WrapText = True

    ws.Columns(1).ColumnWidth = 2
    ws.Columns(2).ColumnWidth = 8
    ws.Columns(3).ColumnWidth = 11
    ws.Range(ws.Cells(1, 4), ws.Cells(1, lastCol)).EntireColumn.ColumnWidth = 14
    MarkCellTotals ws.Range(ws.Cells(3, 4), ws.Cells(tableEnd, totalCol - 1))
    ws.Rows("2:" & tableEnd).AutoFit
    ws.Rows(lastRow - 1).RowHeight = 28: ws.Rows(lastRow).RowHeight = 28

    ' Page setup is cosmetic and needs a working printer driver; never let it stop the report.
    On Error Resume Next
    With ws.PageSetup
        .Orientation = xlLandscape
        .Zoom = False: .FitToPagesWide = 1: .FitToPagesTall = 1
        .CenterHorizontally = True
    End With
    On Error GoTo 0
End Sub

' Makes the "Total: n" part of the mixed cells bold and rust brown.
Private Sub MarkCellTotals(ByVal rng As Range)
    Dim cell As Range, p As Long
    For Each cell In rng.Cells
        p = InStr(CStr(cell.Value), CELL_TOTAL)
        If p > 0 Then
            With cell.Characters(p, Len(cell.Value) - p + 1).Font
                .Bold = True
                .Color = RGB(183, 65, 14)
            End With
        End If
    Next cell
End Sub

' "5 BOXN + 1 BOXN GP" for one station (or all stations when st = "") and destination.
' With more than one wagon type, a second line gives the sum: "Total: 6".
Private Function MixText(ByVal counts As Object, ByVal st As String, ByVal dst As String, _
        ByVal types As Object, ByVal stations As Object) As String
    Dim t As Variant, s As Variant, cnt As Long, parts As String
    Dim total As Long, kinds As Long
    For Each t In types.Keys
        cnt = 0
        If st = "" Then
            For Each s In stations.Keys
                cnt = cnt + CountOf(counts, s & "|" & dst & "|" & t)
            Next s
        Else
            cnt = CountOf(counts, st & "|" & dst & "|" & t)
        End If
        If cnt > 0 Then
            parts = parts & IIf(Len(parts) > 0, " + ", "") & cnt & " " & t
            total = total + cnt: kinds = kinds + 1
        End If
    Next t
    If kinds > 1 Then parts = parts & vbLf & CELL_TOTAL & total
    MixText = parts
End Function

Private Function SumCount(ByVal counts As Object, ByVal st As String, ByVal dst As String, _
        ByVal stations As Object) As Long
    Dim s As Variant
    If st = "" Then
        For Each s In stations.Keys
            SumCount = SumCount + CountOf(counts, s & "|" & dst)
        Next s
    Else
        SumCount = CountOf(counts, st & "|" & dst)
    End If
End Function

Private Function WagonLegend(ByVal types As Object) As String
    Dim map As Range, cell As Range, t As Variant, codes As String, text As String
    Set map = ThisWorkbook.Worksheets(SETUP_SHEET).Range("CI2:CI60")
    For Each t In types.Keys
        If Right$(t, 3) <> " GP" Then
            codes = ""
            For Each cell In map.Cells
                If Len(cell.Value) > 0 And CStr(cell.Offset(0, 1).Value) = t Then
                    If InStr(", " & codes & ",", ", " & cell.Value & ",") = 0 Then
                        codes = codes & IIf(Len(codes) > 0, ", ", "") & cell.Value
                    End If
                End If
            Next cell
            If Len(codes) = 0 Then codes = t
            text = text & IIf(Len(text) > 0, ";   ", "") & t & " = " & codes
        End If
    Next t
    WagonLegend = "Wagon types:  " & text
End Function

Private Sub Bump(ByVal d As Object, ByVal key As String)
    d(key) = CountOf(d, key) + 1
End Sub

Private Function CountOf(ByVal d As Object, ByVal key As String) As Long
    If d.Exists(key) Then CountOf = d(key)
End Function

Private Function CellText(ByVal v As Variant) As String
    If IsError(v) Then Exit Function
    CellText = Trim$(CStr(v))
End Function

Private Function ReportSheet() As Worksheet
    On Error Resume Next
    Set ReportSheet = ThisWorkbook.Worksheets(REPORT_SHEET)
    On Error GoTo 0
    If ReportSheet Is Nothing Then
        Set ReportSheet = ThisWorkbook.Worksheets.Add(After:=ThisWorkbook.Worksheets(SETUP_SHEET))
        ReportSheet.Name = REPORT_SHEET
    End If
End Function

' Reads Report!<col> from row 2 down (until a blank) into an ordered dictionary of names;
' flags receives the next column's Y/N value for each name.
Private Function ReadList(ByVal col As String, ByRef flags As Object) As Object
    Dim ws As Worksheet, r As Long, name As String
    Set ws = ThisWorkbook.Worksheets(SETUP_SHEET)
    Set ReadList = CreateObject("Scripting.Dictionary")
    Set flags = CreateObject("Scripting.Dictionary")
    r = 2
    Do While Len(Trim$(CStr(ws.Range(col & r).Value))) > 0
        name = Trim$(CStr(ws.Range(col & r).Value))
        If Not ReadList.Exists(name) Then
            ReadList.Add name, r
            flags(name) = UCase$(Trim$(CStr(ws.Range(col & r).Offset(0, 1).Value)))
        End If
        r = r + 1
    Loop
End Function

Private Sub AppendToList(ByVal col As String, ByVal name As String, ByVal flag As String, _
        ByVal list As Object, ByVal flags As Object)
    Dim ws As Worksheet, r As Long
    Set ws = ThisWorkbook.Worksheets(SETUP_SHEET)
    r = 2
    Do While Len(Trim$(CStr(ws.Range(col & r).Value))) > 0: r = r + 1: Loop
    ws.Range(col & r).Value = name
    ws.Range(col & r).Offset(0, 1).Value = flag
    list.Add name, r
    flags(name) = flag
End Sub

' Loading stations from Report!CR (row 2 down); the built-in list if that is empty.
Function LoadingStations() As Variant
    Dim ws As Worksheet, r As Long, s As String
    Set ws = ThisWorkbook.Worksheets(SETUP_SHEET)
    r = 2
    Do While Len(Trim$(CStr(ws.Range("CR" & r).Value))) > 0
        s = s & IIf(Len(s) > 0, ",", "") & Trim$(CStr(ws.Range("CR" & r).Value))
        r = r + 1
    Loop
    If Len(s) = 0 Then s = DEFAULT_STATIONS
    LoadingStations = Split(s, ",")
End Function

Private Function ToStrings(ByVal arr As Variant) As Collection
    Dim i As Long
    Set ToStrings = New Collection
    For i = LBound(arr) To UBound(arr): ToStrings.Add CStr(arr(i)): Next i
End Function


' ---------- fetching from FOIS ----------

' Runs ODR_Fetch.py (next to this workbook) to download foistest.csv, foistest0.csv and
' allottest2.csv. Uses the project's venv Python when present. Returns True to go on with
' the import: after a successful fetch, or when the user chooses to use the existing files.
Function FetchFromFois() As Boolean
    Dim folder As String, python As String, script As String, logFile As String
    Dim cmd As String, exitCode As Long, logText As String

    folder = ThisWorkbook.Path
    script = folder & "\ODR_Fetch.py"
    logFile = folder & "\fetch_log.txt"
    python = folder & "\venv\Scripts\python.exe"
    If Len(Dir(python)) = 0 Then python = "python"

    If Len(Dir(script)) = 0 Then
        FetchFromFois = (MsgBox("ODR_Fetch.py was not found in" & vbCrLf & folder & vbCrLf & vbCrLf & _
            "Continue with the existing CSV files?", vbExclamation + vbYesNo, "copy_both") = vbYes)
        Exit Function
    End If

    Application.StatusBar = "Fetching ODR, GPWIS and allotment reports from FOIS..."
    cmd = "cmd /c """"" & python & """ """ & script & """ > """ & logFile & """ 2>&1"""
    On Error Resume Next
    exitCode = CreateObject("WScript.Shell").Run(cmd, 0, True)
    If Err.Number <> 0 Then exitCode = -1: logText = "Could not start Python: " & Err.Description
    On Error GoTo 0
    Application.StatusBar = False

    If exitCode = 0 Then
        FetchFromFois = True
        Exit Function
    End If

    If Len(logText) = 0 Then logText = ReadTextFile(logFile)
    FetchFromFois = (MsgBox("Fetching from FOIS did not fully succeed:" & vbCrLf & vbCrLf & _
        Left$(logText, 900) & vbCrLf & vbCrLf & _
        "Reports that failed keep their previous CSV file." & vbCrLf & _
        "Continue with the import anyway?", vbExclamation + vbYesNo, "copy_both") = vbYes)
End Function

' Fetch only, without importing (for a quick check of the FOIS connection).
Sub fetch_fois()
    Dim ok As Boolean
    ok = FetchFromFois()
    If ok Then MsgBox ReadTextFile(ThisWorkbook.Path & "\fetch_log.txt"), vbInformation, "fetch_fois"
End Sub

Private Function ReadTextFile(ByVal path As String) As String
    Dim f As Integer
    On Error GoTo Done
    If Len(Dir(path)) = 0 Then Exit Function
    f = FreeFile
    Open path For Input As #f
    If LOF(f) > 0 Then ReadTextFile = Input$(LOF(f), #f)
    Close #f
Done:
End Function


' ---------- helpers ----------

' Excel lays out pages through the active printer's driver, and an unreachable network
' printer stops page setup and PDF export at a "Printer Setup" dialog. While the report is
' built and exported, use Windows' built-in "Microsoft Print to PDF" when it is installed.
Private Sub UsePdfPrinter()
    Dim port As String
    If Len(mOriginalPrinter) = 0 Then mOriginalPrinter = Application.ActivePrinter
    On Error Resume Next
    port = CreateObject("WScript.Shell").RegRead( _
        "HKCU\Software\Microsoft\Windows NT\CurrentVersion\Devices\Microsoft Print to PDF")
    If Len(port) > 0 Then Application.ActivePrinter = "Microsoft Print to PDF on " & Split(port, ",")(1)
    On Error GoTo 0
End Sub

Private Sub RestorePrinter()
    If Len(mOriginalPrinter) = 0 Then Exit Sub
    On Error Resume Next
    If Application.ActivePrinter <> mOriginalPrinter Then Application.ActivePrinter = mOriginalPrinter
    On Error GoTo 0
    mOriginalPrinter = ""
End Sub

' Opens a CSV next to this workbook, closing a copy left open by an earlier run first.
Private Function OpenCsv(ByVal fileName As String) As Worksheet
    CloseIfOpen fileName, False
    Set OpenCsv = Workbooks.Open(Filename:=ThisWorkbook.Path & "\" & fileName).Worksheets(1)
End Function

Private Function OpenBackup() As Workbook
    On Error Resume Next
    Set OpenBackup = Workbooks("Backup_Data.xlsx")
    On Error GoTo 0
    If OpenBackup Is Nothing Then
        Set OpenBackup = Workbooks.Open(Filename:=ThisWorkbook.Path & "\Backup_Data.xlsx")
    End If
End Function

Private Sub CloseIfOpen(ByVal bookName As String, ByVal saveIt As Boolean)
    Dim wb As Workbook
    On Error Resume Next
    Set wb = Workbooks(bookName)
    On Error GoTo 0
    If wb Is Nothing Then Exit Sub
    Application.DisplayAlerts = False
    wb.Close SaveChanges:=saveIt
    Application.DisplayAlerts = True
End Sub

Private Function LastRowIn(ByVal ws As Worksheet, ByVal col As String) As Long
    LastRowIn = ws.Cells(ws.Rows.Count, col).End(xlUp).Row
End Function

' Clears any filter left on the sheet. With rows hidden by a filter, finding the last row, clearing
' and copying only see the visible rows, so data would be missed or left behind.
Private Sub ShowAllRows(ByVal ws As Worksheet)
    If ws.FilterMode Then ws.ShowAllData
End Sub

' Last row to clear: at least 1000 (as before), more if the sheet holds more data.
Private Function ClearToRow(ByVal ws As Worksheet) As Long
    ClearToRow = Application.WorksheetFunction.Max(1000, _
        ws.UsedRange.Row + ws.UsedRange.Rows.Count - 1)
End Function

' SpecialCells raises error 1004 when it finds nothing, so a missing blank is not an error.
Private Sub DeleteBlankRows(ByVal rng As Range)
    Dim blanks As Range
    If rng.Row < 2 Then Exit Sub
    On Error Resume Next
    Set blanks = rng.SpecialCells(xlCellTypeBlanks)
    On Error GoTo 0
    If Not blanks Is Nothing Then blanks.EntireRow.Delete
End Sub

' Removes header text rows at the top (data rows start with a serial number in column A).
Private Sub DropLeadingTextRows(ByVal ws As Worksheet)
    Do While LastRowIn(ws, "A") > 1 And Len(ws.Range("A1").Value) > 0 _
             And Not IsNumeric(ws.Range("A1").Value)
        ws.Rows(1).Delete
    Loop
End Sub

' table includes its header row. Pastes the data rows the filter left visible as values
' at dest and returns True; returns False when there are none.
Private Function CopyVisibleRows(ByVal table As Range, ByVal dest As Range, _
        Optional ByVal pasteType As XlPasteType = xlPasteValuesAndNumberFormats) As Boolean
    Dim visible As Range
    If table.Rows.Count < 2 Then Exit Function
    If table.Columns(1).SpecialCells(xlCellTypeVisible).Count < 2 Then Exit Function
    Set visible = table.Offset(1).Resize(table.Rows.Count - 1).SpecialCells(xlCellTypeVisible)
    visible.Copy
    dest.PasteSpecial Paste:=pasteType
    Application.CutCopyMode = False
    CopyVisibleRows = True
End Function

Private Sub AppendValues(ByVal rng As Range, ByVal target As Worksheet)
    Dim nextRow As Long
    ShowAllRows target
    nextRow = LastRowIn(target, "B") + 1
    rng.Copy
    target.Cells(nextRow, 1).PasteSpecial Paste:=xlPasteValuesAndNumberFormats
    Application.CutCopyMode = False
End Sub
