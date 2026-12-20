"""Fetch the FOIS reports that 1INDENT_STATUS_MAIN.xlsm imports and save them as CSV files.

    python ODR_Fetch.py            fetch all three reports
    python ODR_Fetch.py odr gpwis  fetch only the named ones (odr, gpwis, allot)

The CSV files are written next to this script, whatever the current folder is, so the
workbook can run it. A report that fails keeps its previous CSV; the exit code is 1 if any
report failed.
"""
import csv
import datetime
import os
import ssl
import sys
import time

import requests
from bs4 import BeautifulSoup
from requests.adapters import HTTPAdapter

PORTAL_ORIGIN = 'https://www.fois.indianrail.gov.in'
PORTAL = PORTAL_ORIGIN + '/FOISWebPortal/'
# Python's default cipher list leaves this out, which fails the portal's TLS handshake.
LEGACY_CIPHER = 'AES128-GCM-SHA256'
TIMEOUT_SECONDS = (5, 60)  # (connect, read)
# The portal often answers "unable to process your request currently" and then works moments later.
RETRY_DELAYS_SECONDS = (5, 10, 20)
OUTPUT_DIR = os.path.dirname(os.path.abspath(__file__))
DIVISION = 'CKP'


class PortalBusyError(ValueError):
    """The portal answered with its temporary "please try after some time" page."""


def report_specs():
    """Each report: (key, description, page, form data, output file, keep header rows)."""
    today = datetime.date.today()
    tomorrow = today + datetime.timedelta(days=1)
    return [
        # The CAPTCHA value is still hardcoded, so the server may reject this request.
        ('odr', 'ODR rake outstanding', 'FWP_RakeOtsg',
         {'Qry': 'ODR_RK_OTSG', 'Zone': 'SE', 'captchaText': '7d47p'},
         'foistest.csv', True),
        ('gpwis', 'GPWIS station-wise outstanding demand', 'FWP_RASIOSttnWiseOtsgDmndN',
         {'txtDvsn': DIVISION, 'txtClst': '', 'txtSttn': '', 'hidreset': 'A'},
         'foistest0.csv', False),
        ('allot', 'Rake allotment', 'FWP_RASIORakeAlotmentN',
         {'txtDvsn': DIVISION, 'txtClst': '', 'txtSttn': '', 'inptradio': 'A', 'hidreset': 'A',
          'Cday': today.strftime('%d-%m-%Y'), 'NextScndday': tomorrow.strftime('%d-%m-%Y')},
         'allottest2.csv', False),
    ]


def create_ssl_context():
    """Return Python's default TLS settings plus the one older cipher the portal needs."""
    context = ssl.create_default_context()
    default_ciphers = ':'.join(cipher['name'] for cipher in context.get_ciphers())
    context.set_ciphers(default_ciphers + ':' + LEGACY_CIPHER)
    return context


class LegacyCipherAdapter(HTTPAdapter):
    def init_poolmanager(self, *args, **kwargs):
        kwargs['ssl_context'] = create_ssl_context()
        return super().init_poolmanager(*args, **kwargs)


def create_session():
    session = requests.Session()
    session.mount(PORTAL_ORIGIN + '/', LegacyCipherAdapter())
    return session


def find_data_table(soup):
    """Return the table with the most data rows, ignoring tables that wrap others."""
    tables = [table for table in soup.find_all('table') if not table.find('table')]
    best_table = max(tables, key=lambda table: len(table.select('tr:has(td)')), default=None)
    if best_table is None or not best_table.select('tr:has(td)'):
        raise ValueError('no data table in the response (was the request rejected?)')
    return best_table


def extract_rows(table, keep_headers):
    """Return the table's rows as lists of text. Header rows are kept once, or dropped."""
    rows = []
    seen_headers = set()
    for tr in table.find_all('tr'):
        row = [cell.get_text(strip=True) for cell in tr.find_all(['th', 'td'])]
        if not row:
            continue
        if not tr.find('td'):
            if not keep_headers or tuple(row) in seen_headers:
                continue
            seen_headers.add(tuple(row))
        rows.append(row)
    return rows


def write_csv(rows, path):
    """Write through a temp file so a failure can't damage the previous export."""
    temp_path = path + '.tmp'
    try:
        # utf-8-sig lets Excel on Windows detect the encoding, including Hindi text.
        with open(temp_path, 'w', newline='', encoding='utf-8-sig') as csv_file:
            csv.writer(csv_file).writerows(rows)
        os.replace(temp_path, path)
    except Exception:
        if os.path.exists(temp_path):
            os.remove(temp_path)
        raise


def check_portal_error(soup):
    """Raise if this is the portal's error page, which it sends with a normal 200 status."""
    error = soup.find(id='ErrMsg')
    if error is None:
        return
    message = error.get_text(' ', strip=True)
    if 'TRY AFTER SOME TIME' in message.upper():
        raise PortalBusyError('FOIS is busy: ' + message)
    raise ValueError('FOIS returned an error: ' + message)


def request_page(session, page, form_data):
    response = session.post(PORTAL + page, data=form_data, timeout=TIMEOUT_SECONDS)
    response.raise_for_status()
    soup = BeautifulSoup(response.content, 'html.parser')
    check_portal_error(soup)
    return soup


def request_page_with_retry(session, page, form_data):
    """Request a page, waiting and trying again while the portal says it is busy."""
    for delay in RETRY_DELAYS_SECONDS:
        try:
            return request_page(session, page, form_data)
        except PortalBusyError:
            time.sleep(delay)
    return request_page(session, page, form_data)


def fetch_report(session, page, form_data, output_file, keep_headers):
    soup = request_page_with_retry(session, page, form_data)
    rows = extract_rows(find_data_table(soup), keep_headers)
    write_csv(rows, os.path.join(OUTPUT_DIR, output_file))
    return len(rows)


def main(argv):
    specs = report_specs()
    known = [spec[0] for spec in specs]
    wanted = [arg.lower() for arg in argv] or known
    unknown = [name for name in wanted if name not in known]
    if unknown:
        print('Unknown report: {} (choose from {})'.format(', '.join(unknown), ', '.join(known)),
              file=sys.stderr)
        return 2

    failed = []
    with create_session() as session:
        for key, description, page, form_data, output_file, keep_headers in specs:
            if key not in wanted:
                continue
            try:
                count = fetch_report(session, page, form_data, output_file, keep_headers)
                print('OK     {:<6} {} rows -> {} ({})'.format(key, count, output_file, description))
            except (requests.RequestException, ValueError, OSError) as error:
                failed.append(key)
                print('FAILED {:<6} {}: {} (kept the previous {})'.format(
                    key, description, error, output_file), file=sys.stderr)
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
