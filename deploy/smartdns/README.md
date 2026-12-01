# MihMih Smart DNS

Установщик для отдельного VPS. Избранные домены получают IPv4 сервера в DNS-ответе. HAProxy по SNI пересылает их HTTPS-трафик к исходным серверам, сохраняя сквозной TLS. Российские зоны и сервисы из отдельного списка резолвятся через Яндекс DNS, остальные домены через Cloudflare и Google DoH.

## Установка

Нужен Debian или Ubuntu с systemd, APT и Python 3 на amd64 или arm64. На выбранном IPv4 должны быть свободны UDP и TCP 53 и TCP 443. Замените `203.0.113.10` на публичный IPv4 клиента. Для нескольких клиентов повторите `--allow`. В межсетевом экране VPS разрешите этим клиентам доступ к указанным портам. Для запуска из root замените `sudo bash` на `bash`.

```bash
curl -fsSL https://raw.githubusercontent.com/Michailseleznev/mosdns-smartdns/smartdns-v1.0.0/deploy/smartdns/install.sh | sudo bash -s -- --allow 203.0.113.10
```

Укажите выведенный IP в настройках DNS клиента. Если VPS за NAT, добавьте `--public-ip` с внешним адресом, на который перенаправлены порты. Чтобы выбрать локальный адрес, добавьте `--bind-ip`.

### DoH и DoT

Создайте A-запись для своего DNS-имени и откройте TCP 80 для проверки домена Let's Encrypt. Добавьте TCP 853 в правила доступа клиентов для DoT.

```bash
curl -fsSL https://raw.githubusercontent.com/Michailseleznev/mosdns-smartdns/smartdns-v1.0.0/deploy/smartdns/install.sh | sudo bash -s -- --allow 203.0.113.10 --tls-domain dns.example.net --email admin@example.net
```

DoH будет доступен по `https://dns.example.net/dns-query`, DoT по `dns.example.net:853`. Certbot обновляет сертификат через порт 80 и вызывает перезагрузку конфигурации HAProxy. Если сертификат уже есть, передайте `--tls-cert /path/fullchain.pem --tls-key /path/privkey.pem` вместо `--email`. После обновления своего сертификата повторите команду.

## Обслуживание

- Повторите установку с нужными параметрами, чтобы обновить адрес или список клиентов. Для своего списка доменов передайте `--domains /path/domains.txt` с одним доменом на строку. Правило охватывает домен и его поддомены.
- Конфигурация хранится в `/etc/mihmih-smartdns/`. Для журнала выполните `sudo journalctl -u mihmih-smartdns-resolver -u mihmih-smartdns-proxy`.
- MosDNS устанавливается из релиза v5.3.4 после проверки SHA-256. HAProxy и nftables устанавливаются через APT. [Релиз MosDNS](https://github.com/IrineSistiana/mosdns/releases/tag/v5.3.4) · [Документация HAProxy](https://docs.haproxy.org/2.4/configuration.html)
