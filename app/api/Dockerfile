FROM node:22-alpine
WORKDIR /app
COPY package.json ./
# TP7 : npm et corepack ne servent qu'à l'installation ; on les retire de l'image finale
# (ils portaient les 10 vulnérabilités HIGH relevées par Trivy, aucune dans les dépendances de l'app)
RUN npm install --omit=dev \
 && rm -rf /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack \
           /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack
COPY server.js ./

ARG APP_VERSION=v1
ARG BREAK_HEALTH=false
ENV APP_VERSION=${APP_VERSION} BREAK_HEALTH=${BREAK_HEALTH}

USER node
EXPOSE 3000
CMD ["node", "server.js"]
