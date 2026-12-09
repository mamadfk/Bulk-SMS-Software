import 'dart:async';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:spreadsheet_decoder/spreadsheet_decoder.dart';

void main() {
  runApp(const ExcelSmsApp());
}

class ExcelSmsApp extends StatelessWidget {
  const ExcelSmsApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'ارسال پیامک از اکسل',
      theme: ThemeData(
        colorSchemeSeed: Colors.teal,
        useMaterial3: true,
      ),
      builder: (context, child) {
        return Directionality(
          textDirection: TextDirection.rtl,
          child: child!,
        );
      },
      home: const SmsHomePage(),
    );
  }
}

class SimCardInfo {
  final int subscriptionId;
  final int slotIndex;
  final String displayName;
  final String carrierName;

  SimCardInfo({
    required this.subscriptionId,
    required this.slotIndex,
    required this.displayName,
    required this.carrierName,
  });

  factory SimCardInfo.fromMap(Map<dynamic, dynamic> map) {
    return SimCardInfo(
      subscriptionId: map['subscriptionId'] as int,
      slotIndex: map['slotIndex'] as int,
      displayName: (map['displayName'] ?? '').toString(),
      carrierName: (map['carrierName'] ?? '').toString(),
    );
  }

  String get label {
    final op = carrierName.isNotEmpty ? carrierName : displayName;
    return 'سیم‌کارت $slotIndex ($op)';
  }
}

enum SendStatus { pending, sending, sent, failed, invalid }

class ContactRow {
  final int rowIndex;
  final String name;
  final String rawPhone;
  final String normalizedPhone;
  final bool isValid;
  SendStatus status;
  String? errorMessage;

  ContactRow({
    required this.rowIndex,
    required this.name,
    required this.rawPhone,
    required this.normalizedPhone,
    required this.isValid,
    this.status = SendStatus.pending,
    this.errorMessage,
  });
}

class SmsHomePage extends StatefulWidget {
  const SmsHomePage({super.key});

  @override
  State<SmsHomePage> createState() => _SmsHomePageState();
}

class _SmsHomePageState extends State<SmsHomePage> {
  static const MethodChannel _smsChannel =
      MethodChannel('com.example.excel_sms/sms');

  String? _fileName;
  SpreadsheetDecoder? _decoder;
  List<String> _sheetNames = [];
  String? _selectedSheet;
  List<List<dynamic>> _rawRows = [];
  bool _hasHeaderRow = true;

  int? _nameColIndex;
  int? _phoneColIndex;
  List<ContactRow> _contacts = [];

  List<SimCardInfo> _simCards = [];
  SimCardInfo? _selectedSim;

  final TextEditingController _messageController = TextEditingController(
    text: 'سلام {name} عزیز، وقت بخیر.',
  );
  int _cooldownSeconds = 5;

  bool _isSending = false;
  bool _shouldStop = false;
  int _sentCount = 0;
  int _failedCount = 0;
  int _cooldownRemaining = 0;

  @override
  void initState() {
    super.initState();
    _initPermissionsAndSims();
  }

  @override
  void dispose() {
    _messageController.dispose();
    super.dispose();
  }

  Future<void> _initPermissionsAndSims() async {
    final statuses = await [
      Permission.sms,
      Permission.phone,
    ].request();

    if (statuses[Permission.phone]?.isGranted == true) {
      await _loadSimCards();
    }
  }

  Future<void> _loadSimCards() async {
    try {
      final List<dynamic>? result =
          await _smsChannel.invokeMethod('getSimCards');
      if (result != null) {
        final sims = result.map((e) => SimCardInfo.fromMap(e)).toList();
        setState(() {
          _simCards = sims;
          if (sims.isNotEmpty) {
            _selectedSim = sims.first;
          }
        });
      }
    } catch (e) {
      _showSnack('خطا در دریافت لیست سیم‌کارت‌ها: $e');
    }
  }

  Future<void> _pickExcelFile() async {
    if (_isSending) return;
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['xlsx'],
      );
      if (result == null || result.files.single.path == null) return;

      final file = File(result.files.single.path!);
      final bytes = await file.readAsBytes();
      final decoder = SpreadsheetDecoder.decodeBytes(bytes);

      if (decoder.tables.isEmpty) {
        _showSnack('فایل اکسل خالی است.');
        return;
      }

      setState(() {
        _fileName = result.files.single.name;
        _decoder = decoder;
        _sheetNames = decoder.tables.keys.toList();
        _selectedSheet = _sheetNames.first;
      });
      _loadSheet(_selectedSheet!);
    } catch (e) {
      _showSnack('خطا در خواندن فایل اکسل: $e');
    }
  }

  void _loadSheet(String sheetName) {
    final table = _decoder?.tables[sheetName];
    if (table == null) return;

    setState(() {
      _rawRows = table.rows;
      _nameColIndex = null;
      _phoneColIndex = null;
      _contacts = [];

      if (_rawRows.isNotEmpty && _rawRows.first.isNotEmpty) {
        _nameColIndex = 0;
        if (_rawRows.first.length > 1) {
          _phoneColIndex = 1;
        }
      }
    });
    _rebuildContacts();
  }

  String _cellToString(dynamic cell) {
    if (cell == null) return '';
    if (cell is double) {
      if (cell == cell.truncateToDouble()) {
        return cell.toInt().toString();
      }
      return cell.toString();
    }
    return cell.toString().trim();
  }

  String _normalizePhoneNumber(String input) {
    const persianDigits = '۰۱۲۳۴۵۶۷۸۹';
    const arabicDigits = '٠١٢٣٤٥٦٧٨٩';

    final buffer = StringBuffer();
    for (int i = 0; i < input.length; i++) {
      final ch = input[i];
      final pIndex = persianDigits.indexOf(ch);
      final aIndex = arabicDigits.indexOf(ch);
      if (pIndex != -1) {
        buffer.write(pIndex);
      } else if (aIndex != -1) {
        buffer.write(aIndex);
      } else {
        buffer.write(ch);
      }
    }

    String digits = buffer.toString().replaceAll(RegExp(r'[^0-9]'), '');
    if (digits.isEmpty) return '';

    if (digits.startsWith('0098') && digits.length >= 13) {
      digits = '0${digits.substring(4)}';
    } else if (digits.startsWith('98') && digits.length >= 12) {
      digits = '0${digits.substring(2)}';
    } else if (digits.length == 10 && !digits.startsWith('0')) {
      digits = '0$digits';
    }

    return digits;
  }

  bool _isValidPhone(String normalized) {
    return RegExp(r'^0\d{9,10}$').hasMatch(normalized);
  }

  void _rebuildContacts() {
    if (_rawRows.isEmpty || _phoneColIndex == null) {
      setState(() => _contacts = []);
      return;
    }

    final startRow = _hasHeaderRow ? 1 : 0;
    final List<ContactRow> list = [];

    for (int i = startRow; i < _rawRows.length; i++) {
      final row = _rawRows[i];
      final rawName = (_nameColIndex != null && _nameColIndex! < row.length)
          ? _cellToString(row[_nameColIndex!])
          : '';
      final rawPhone = (_phoneColIndex! < row.length)
          ? _cellToString(row[_phoneColIndex!])
          : '';

      if (rawName.isEmpty && rawPhone.isEmpty) continue;

      final normalized = _normalizePhoneNumber(rawPhone);
      final valid = _isValidPhone(normalized);

      list.add(ContactRow(
        rowIndex: i + 1,
        name: rawName,
        rawPhone: rawPhone,
        normalizedPhone: normalized,
        isValid: valid,
        status: valid ? SendStatus.pending : SendStatus.invalid,
      ));
    }

    setState(() {
      _contacts = list;
      _sentCount = 0;
      _failedCount = 0;
    });
  }

  List<String> _getColumnLabels() {
    if (_rawRows.isEmpty) return [];
    final maxCols = _rawRows.fold<int>(
        0, (prev, row) => row.length > prev ? row.length : prev);
    final firstRow = _rawRows.first;

    return List.generate(maxCols, (index) {
      final colLetter = String.fromCharCode(65 + (index % 26));
      if (_hasHeaderRow && index < firstRow.length) {
        final title = _cellToString(firstRow[index]);
        if (title.isNotEmpty) {
          return 'ستون $colLetter ($title)';
        }
      }
      return 'ستون $colLetter';
    });
  }

  void _insertNameVariable() {
    final text = _messageController.text;
    final selection = _messageController.selection;
    final insertAt = selection.isValid ? selection.start : text.length;
    final endAt = selection.isValid ? selection.end : text.length;
    final newText = text.replaceRange(insertAt, endAt, '{name}');
    _messageController.value = TextEditingValue(
      text: newText,
      selection: TextSelection.collapsed(offset: insertAt + 6),
    );
    setState(() {});
  }

  String _buildMessageFor(ContactRow contact) {
    return _messageController.text
        .replaceAll('{name}', contact.name)
        .replaceAll('{نام}', contact.name);
  }

  Future<void> _startSending() async {
    final smsPermission = await Permission.sms.request();
    if (!smsPermission.isGranted) {
      _showSnack('برای ارسال پیامک باید دسترسی SMS را تایید کنید.');
      return;
    }

    if (_messageController.text.trim().isEmpty) {
      _showSnack('متن پیامک نمی‌تواند خالی باشد.');
      return;
    }

    final validContacts = _contacts.where((c) => c.isValid).toList();
    if (validContacts.isEmpty) {
      _showSnack('هیچ شماره معتبری برای ارسال وجود ندارد.');
      return;
    }

    setState(() {
      _isSending = true;
      _shouldStop = false;
      _sentCount = 0;
      _failedCount = 0;
      _cooldownRemaining = 0;
      for (final c in _contacts) {
        c.status = c.isValid ? SendStatus.pending : SendStatus.invalid;
        c.errorMessage = null;
      }
    });

    for (int i = 0; i < validContacts.length; i++) {
      if (_shouldStop) break;

      final contact = validContacts[i];
      setState(() {
        contact.status = SendStatus.sending;
      });

      final msgText = _buildMessageFor(contact);
      try {
        await _smsChannel.invokeMethod('sendSms', {
          'phone': contact.normalizedPhone,
          'message': msgText,
          'subscriptionId': _selectedSim?.subscriptionId ?? -1,
        });
        setState(() {
          contact.status = SendStatus.sent;
          _sentCount++;
        });
      } catch (e) {
        setState(() {
          contact.status = SendStatus.failed;
          contact.errorMessage = e.toString();
          _failedCount++;
        });
      }

      if (i < validContacts.length - 1 && !_shouldStop && _cooldownSeconds > 0) {
        for (int sec = _cooldownSeconds; sec > 0; sec--) {
          if (_shouldStop) break;
          setState(() => _cooldownRemaining = sec);
          await Future.delayed(const Duration(seconds: 1));
        }
        setState(() => _cooldownRemaining = 0);
      }
    }

    setState(() {
      _isSending = false;
      _cooldownRemaining = 0;
    });

    _showSnack(_shouldStop ? 'ارسال متوقف شد.' : 'عملیات ارسال به پایان رسید.');
  }

  void _stopSending() {
    setState(() {
      _shouldStop = true;
    });
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    final columnLabels = _getColumnLabels();
    final validCount = _contacts.where((c) => c.isValid).length;
    final invalidCount = _contacts.length - validCount;
    final sampleContact = _contacts.isNotEmpty
        ? _contacts.firstWhere((c) => c.isValid, orElse: () => _contacts.first)
        : null;

    return Scaffold(
      appBar: AppBar(
        title: const Text('ارسال پیامک گروهی از اکسل'),
        actions: [
          IconButton(
            tooltip: 'بروزرسانی سیم‌کارت‌ها',
            icon: const Icon(Icons.sim_card_outlined),
            onPressed: _isSending ? null : _initPermissionsAndSims,
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          _fileName ?? 'فایلی انتخاب نشده است (.xlsx)',
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                      ),
                      FilledButton.icon(
                        onPressed: _isSending ? null : _pickExcelFile,
                        icon: const Icon(Icons.upload_file),
                        label: const Text('انتخاب اکسل'),
                      ),
                    ],
                  ),
                  if (_sheetNames.length > 1) ...[
                    const SizedBox(height: 12),
                    DropdownButtonFormField<String>(
                      value: _selectedSheet,
                      decoration: const InputDecoration(
                        labelText: 'انتخاب شیت (صفحه)',
                        border: OutlineInputBorder(),
                      ),
                      items: _sheetNames
                          .map((s) => DropdownMenuItem(value: s, child: Text(s)))
                          .toList(),
                      onChanged: _isSending
                          ? null
                          : (val) {
                              if (val != null) {
                                setState(() => _selectedSheet = val);
                                _loadSheet(val);
                              }
                            },
                    ),
                  ],
                  if (_rawRows.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('سطر اول عنوان ستون‌هاست'),
                      value: _hasHeaderRow,
                      onChanged: _isSending
                          ? null
                          : (val) {
                              setState(() => _hasHeaderRow = val);
                              _rebuildContacts();
                            },
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          if (columnLabels.isNotEmpty)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Text(
                      'تنظیم ستون‌های اکسل',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 12),
                    DropdownButtonFormField<int?>(
                      value: (_nameColIndex != null &&
                              _nameColIndex! < columnLabels.length)
                          ? _nameColIndex
                          : null,
                      decoration: const InputDecoration(
                        labelText: 'ستون نام (برای متغیر {name})',
                        border: OutlineInputBorder(),
                      ),
                      items: [
                        const DropdownMenuItem<int?>(
                          value: null,
                          child: Text('بدون ستون نام'),
                        ),
                        ...List.generate(
                          columnLabels.length,
                          (i) => DropdownMenuItem<int?>(
                            value: i,
                            child: Text(columnLabels[i]),
                          ),
                        ),
                      ],
                      onChanged: _isSending
                          ? null
                          : (val) {
                              setState(() => _nameColIndex = val);
                              _rebuildContacts();
                            },
                    ),
                    const SizedBox(height: 12),
                    DropdownButtonFormField<int>(
                      value: (_phoneColIndex != null &&
                              _phoneColIndex! < columnLabels.length)
                          ? _phoneColIndex
                          : null,
                      decoration: const InputDecoration(
                        labelText: 'ستون شماره موبایل',
                        border: OutlineInputBorder(),
                      ),
                      items: List.generate(
                        columnLabels.length,
                        (i) => DropdownMenuItem<int>(
                          value: i,
                          child: Text(columnLabels[i]),
                        ),
                      ),
                      onChanged: _isSending
                          ? null
                          : (val) {
                              setState(() => _phoneColIndex = val);
                              _rebuildContacts();
                            },
                    ),
                  ],
                ),
              ),
            ),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  DropdownButtonFormField<SimCardInfo>(
                    value: _selectedSim,
                    decoration: const InputDecoration(
                      labelText: 'انتخاب سیم‌کارت ارسال‌کننده',
                      border: OutlineInputBorder(),
                      prefixIcon: Icon(Icons.sim_card),
                    ),
                    items: _simCards
                        .map((sim) => DropdownMenuItem(
                              value: sim,
                              child: Text(sim.label),
                            ))
                        .toList(),
                    onChanged: _isSending
                        ? null
                        : (val) => setState(() => _selectedSim = val),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text('فاصله زمانی بین پیامک‌ها (کول‌دان):'),
                      Text(
                        '$_cooldownSeconds ثانیه',
                        style: const TextStyle(
                            fontWeight: FontWeight.bold, color: Colors.teal),
                      ),
                    ],
                  ),
                  Slider(
                    min: 0,
                    max: 60,
                    divisions: 60,
                    value: _cooldownSeconds.toDouble(),
                    label: '$_cooldownSeconds ثانیه',
                    onChanged: _isSending
                        ? null
                        : (val) =>
                            setState(() => _cooldownSeconds = val.round()),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        'متن پیامک',
                        style: TextStyle(fontWeight: FontWeight.bold),
                      ),
                      ActionChip(
                        avatar: const Icon(Icons.add, size: 18),
                        label: const Text('درج متغیر نام {name}'),
                        onPressed: _isSending ? null : _insertNameVariable,
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _messageController,
                    enabled: !_isSending,
                    maxLines: 4,
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(
                      hintText: 'متن خود را بنویسید... مثلا: سلام {name} عزیز',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'تعداد کاراکتر: ${_messageController.text.length}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  if (sampleContact != null) ...[
                    const Divider(),
                    Text(
                      'پیش‌نمایش برای ردیف اول (${sampleContact.normalizedPhone}):',
                      style: Theme.of(context).textTheme.labelMedium,
                    ),
                    const SizedBox(height: 4),
                    Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: Colors.teal.shade50,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(_buildMessageFor(sampleContact)),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          if (_isSending || _sentCount > 0 || _failedCount > 0) ...[
            Card(
              color: Colors.teal.shade50,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  children: [
                    LinearProgressIndicator(
                      value: validCount > 0
                          ? (_sentCount + _failedCount) / validCount
                          : 0,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'ارسال موفق: $_sentCount | خطا: $_failedCount | کل معتبر: $validCount',
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    if (_cooldownRemaining > 0)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(
                          'کول‌دان تا پیامک بعدی: $_cooldownRemaining ثانیه...',
                          style: TextStyle(color: Colors.orange.shade800),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
          ],
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed:
                      (_isSending || validCount == 0) ? null : _startSending,
                  icon: const Icon(Icons.send),
                  label: Text('شروع ارسال ($validCount شماره)'),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                ),
              ),
              if (_isSending) ...[
                const SizedBox(width: 8),
                FilledButton.icon(
                  onPressed: _stopSending,
                  icon: const Icon(Icons.stop),
                  label: const Text('توقف'),
                  style: FilledButton.styleFrom(
                    backgroundColor: Colors.red,
                    padding: const EdgeInsets.symmetric(
                        vertical: 14, horizontal: 20),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 16),
          if (_contacts.isNotEmpty) ...[
            Text(
              'پیش‌نمایش مخاطبین (معتبر: $validCount | نامعتبر: $invalidCount)',
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            ListView.separated(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: _contacts.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (context, index) {
                final c = _contacts[index];
                return ListTile(
                  dense: true,
                  leading: _buildStatusIcon(c.status),
                  title: Text(c.name.isNotEmpty ? c.name : '(بدون نام)'),
                  subtitle: Text(
                    c.isValid
                        ? 'شماره نهایی: ${c.normalizedPhone}'
                        : 'شماره نامعتبر (${c.rawPhone})',
                  ),
                  trailing: c.rawPhone != c.normalizedPhone && c.isValid
                      ? Text(
                          'اصلاح شد',
                          style: TextStyle(
                              fontSize: 11, color: Colors.teal.shade700),
                        )
                      : null,
                );
              },
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildStatusIcon(SendStatus status) {
    switch (status) {
      case SendStatus.pending:
        return const Icon(Icons.schedule, color: Colors.grey);
      case SendStatus.sending:
        return const SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(strokeWidth: 2),
        );
      case SendStatus.sent:
        return const Icon(Icons.check_circle, color: Colors.green);
      case SendStatus.failed:
        return const Icon(Icons.error, color: Colors.red);
      case SendStatus.invalid:
        return const Icon(Icons.warning_amber, color: Colors.orange);
    }
  }
}