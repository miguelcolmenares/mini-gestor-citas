#!/usr/bin/env bash
# Pipeline de integración continua para servicios en la nube (Travis CI,
# GitHub Actions y Codeship). Hace lo mismo que el Jenkinsfile, en el mismo
# orden, para que los tres servicios verifiquen el proyecto igual:
#   1. Verificar herramientas        5. Pruebas (pytest + cobertura >= 80 %)
#   2. Construir imagen de la API    6. Prueba de humo del contenedor real
#   3. Validar docker-compose.yml    7. Limpieza (siempre, pase o falle)
#   4. Calidad de código (ruff) y base de datos de prueba
#
# Uso:  bash scripts/ci.sh
set -euo pipefail

# Identificador único por ejecución, según el servicio que la lance.
ID="${TRAVIS_BUILD_NUMBER:-${GITHUB_RUN_ID:-${CI_BUILD_ID:-local}}}"
IMAGEN_API="citas-api:ci-$ID"
IMAGEN_TEST="citas-api-tests:ci-$ID"
RED="citas-ci-net-$ID"
DB="citas-ci-db-$ID"
API="citas-ci-api-$ID"
PRUEBAS="citas-ci-pruebas-$ID"
# Credenciales solo para la base de datos temporal de las pruebas.
POSTGRES_USER=citas_ci
POSTGRES_PASSWORD=citas_ci
POSTGRES_DB=citas
DATABASE_URL="postgresql://$POSTGRES_USER:$POSTGRES_PASSWORD@$DB:5432/$POSTGRES_DB"

etapa() { echo; echo "===== $* ====="; }

limpiar() {
    etapa "Limpieza"
    docker rm -f "$PRUEBAS" "$API" "$DB" >/dev/null 2>&1 || true
    docker network rm "$RED" >/dev/null 2>&1 || true
    docker rmi "$IMAGEN_TEST" "$IMAGEN_API" >/dev/null 2>&1 || true
    rm -f .env
}
trap limpiar EXIT

etapa "1. Verificar herramientas"
docker --version
git log -1 --oneline || true

etapa "2. Construir imagen de la API"
docker build -t "$IMAGEN_API" .

etapa "3. Validar docker-compose.yml"
cp .env.example .env
if docker compose version >/dev/null 2>&1; then
    docker compose config --quiet
elif command -v docker-compose >/dev/null 2>&1; then
    docker-compose config --quiet
else
    echo "Docker Compose no está instalado en este servicio; se omite la validación."
fi

etapa "4. Calidad de código (ruff)"
docker build -f Dockerfile.test --build-arg IMAGEN_API="$IMAGEN_API" -t "$IMAGEN_TEST" .
docker run --rm "$IMAGEN_TEST" ruff check .

etapa "4b. Levantar base de datos de prueba"
docker network create "$RED" >/dev/null
docker run -d --name "$DB" --network "$RED" \
    -e POSTGRES_USER="$POSTGRES_USER" \
    -e POSTGRES_PASSWORD="$POSTGRES_PASSWORD" \
    -e POSTGRES_DB="$POSTGRES_DB" \
    postgres:17 >/dev/null
for _ in $(seq 1 30); do
    if docker exec "$DB" pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB" >/dev/null 2>&1; then
        echo "PostgreSQL listo"
        break
    fi
    sleep 2
done
docker exec "$DB" pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB"

etapa "5. Pruebas"
mkdir -p reportes
estado=0
docker run --name "$PRUEBAS" --network "$RED" -e DATABASE_URL="$DATABASE_URL" "$IMAGEN_TEST" || estado=$?
docker cp "$PRUEBAS":/code/reportes/. reportes/ >/dev/null 2>&1 || true
[ "$estado" -eq 0 ] || { echo "Las pruebas fallaron"; exit "$estado"; }

etapa "6. Prueba de humo"
docker run -d --name "$API" --network "$RED" -e DATABASE_URL="$DATABASE_URL" "$IMAGEN_API" >/dev/null
if ! docker run --rm -i --network "$RED" "$IMAGEN_API" python - "http://$API:8000" < scripts/prueba_humo.py; then
    docker logs "$API" || true
    exit 1
fi

echo
echo "Integración exitosa: imagen construida, lint sin errores, pruebas y prueba de humo en verde."
