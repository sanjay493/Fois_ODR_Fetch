import requests
from bs4 import BeautifulSoup
import csv
import datetime


def get_current_date():
    today = datetime.date.today()
    return today.strftime('%d-%m-%Y')


def get_next_date():
    today = datetime.date.today()
    tomorrow = today + datetime.timedelta(days=1)
    return tomorrow.strftime('%d-%m-%Y')


# url = 'https://www.allsides.com/media-bias/media-bias-ratings'
page = requests.post('http://www.fois.indianrail.gov.in/FOISWebPortal/FWP_RakeOtsg',
                     {"Qry": "ODR_RK_OTSG", "Zone": "SE", "captchaText": "p4rch"})
#print(page.text)
soup = BeautifulSoup(page.text, features='html.parser')
title = soup.title.text
print(title)
csv_writer = csv.writer(open('foistest.csv', '+w'))
page_table_body = soup.find('tbody')

for tr0 in soup.find_all('tr'):
    data0 = []
    # # # for table Data
    for td0 in tr0.find_all('td'):
        data0.append(td0.text.strip())
    if data0:
        # print(data)
        csv_writer.writerow(data0)


page1 = requests.post('http://www.fois.indianrail.gov.in/FOISWebPortal/FWP_RASIOSttnWiseOtsgDmndN',
                      data={"txtDvsn": "CKP", "txtClst": "", "txtSttn": "", "hidreset": "A"})

soup1 = BeautifulSoup(page1.text, features='html.parser')
title1 = soup1.title.text
print(title1)
csv_writer1 = csv.writer(open('foistest0.csv', '+w'))
page_table_body1 = soup.find('tbody')

for tr1 in soup1.find_all('tr'):
    data1 = []

    # # # # for table Data
    for td1 in tr1.find_all('td'):
        data1.append(td1.text.strip())
    if data1:
        csv_writer1.writerow(data1)


page2 = requests.post('http://www.fois.indianrail.gov.in/FOISWebPortal/FWP_RASIORakeAlotmentN',
                      data={"txtDvsn": "CKP", "txtClst": "", "txtSttn": "", "inptradio": "A", "hidreset": "A", "Cday": get_current_date(), "NextScndday": get_next_date()})

# print(page2.text)
soup2 = BeautifulSoup(page2.text, features='html.parser')
title2 = soup2.title.text
print(title2)
csv_writer2 = csv.writer(open('allottest2.csv', '+w'))
page_table_body2 = soup2.find('tbody')

for tr2 in soup2.find_all('tr'):
    data2 = []

    # # # for table Data
    for td2 in tr2.find_all('td'):
        data2.append(td2.text.strip())
    if data2:
        #         #         #print("Inserting Table Data :{}".format(','.join(data)))
        csv_writer2.writerow(data2)
