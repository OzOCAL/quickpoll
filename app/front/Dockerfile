FROM nginx:1.27-alpine
# TP7 : l'image de base date de 2025 ; on applique les correctifs Alpine (curl, openssl, libxml2…)
RUN apk upgrade --no-cache
COPY nginx.conf /etc/nginx/conf.d/default.conf
COPY index.html /usr/share/nginx/html/index.html
