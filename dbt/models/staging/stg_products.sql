{{
    config(
        materialized = 'view'
    )
}}

with source as (
    select
        product_id,
        product_name,
        category,
        price,
        cost,
        created_at,
        _ingested_at
    from {{ source('raw_ecommerce', 'raw_products') }}
)

select
    product_id,
    trim(product_name) as product_name,
    trim(category) as category,
    cast(price as numeric) as price,
    cast(cost as numeric) as cost,
    cast(price - cost as numeric) as gross_margin_per_unit,
    {{ calculate_margin_percentage('price', 'cost') }} as margin_percentage,
    created_at,
    _ingested_at
from source
